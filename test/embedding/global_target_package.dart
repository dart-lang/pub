// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:pub/src/exit_codes.dart' as exit_codes;
import 'package:pub/src/path.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../descriptor.dart' as d;
import '../test_pub.dart';
import 'embedding_test.dart';

void testGlobalTargetPackage() {
  group('onGlobalTargetPackageResolved', () {
    Future<List<Map<String, Object?>>> runGlobalEmbedding(
      List<String> args, {
      Map<String, String?>? environment,
      dynamic exitCode = 0,
    }) async {
      final recordFile = File(
        p.join(d.sandbox, 'global_target_packages.jsonl'),
      );
      if (recordFile.existsSync()) {
        recordFile.deleteSync();
      }
      final buffer = StringBuffer();
      await runEmbeddingToBuffer(
        args,
        buffer,
        environment: {
          '_PUB_TEST_GLOBAL_TARGET_PACKAGE_FILE': recordFile.path,
          ...?environment,
        },
        exitCode: exitCode,
      );
      if (!recordFile.existsSync()) {
        return const [];
      }
      final lines =
          recordFile
              .readAsLinesSync()
              .where((line) => line.trim().isNotEmpty)
              .toList();
      return [
        for (final line in lines) (jsonDecode(line) as Map<String, Object?>),
      ];
    }

    Map<String, String?> publicPubDevEnv(PackageServer server) => {
      '_PUB_TEST_DEFAULT_HOSTED_URL': server.url,
      'PUB_HOSTED_URL': null,
    };

    test('reports public pub.dev global activate with omitted, any, and '
        'explicit canonical constraints, including re-activation', () async {
      final server = await servePackages();
      server
        ..serve('foo', '1.0.0')
        ..serve('foo', '1.2.3')
        ..serve('foo', '2.0.0');

      // Omitted constraint (VersionConstraint.any) omits constraint field.
      expect(
        await runGlobalEmbedding([
          'pub',
          'global',
          'activate',
          'foo',
        ], environment: publicPubDevEnv(server)),
        [
          {'package': 'foo', 'version': '2.0.0'},
        ],
      );

      // Explicit `any` also omits constraint field.
      expect(
        await runGlobalEmbedding([
          'pub',
          'global',
          'activate',
          'foo',
          'any',
        ], environment: publicPubDevEnv(server)),
        [
          {'package': 'foo', 'version': '2.0.0'},
        ],
      );

      // Explicit caret constraint.
      expect(
        await runGlobalEmbedding([
          'pub',
          'global',
          'activate',
          'foo',
          '^1.0.0',
        ], environment: publicPubDevEnv(server)),
        [
          {'package': 'foo', 'version': '1.2.3', 'constraint': '^1.0.0'},
        ],
      );

      // Re-activation at same version still reports.
      expect(
        await runGlobalEmbedding([
          'pub',
          'global',
          'activate',
          'foo',
          '^1.0.0',
        ], environment: publicPubDevEnv(server)),
        [
          {'package': 'foo', 'version': '1.2.3', 'constraint': '^1.0.0'},
        ],
      );

      // Extra whitespace is canonicalized via VersionConstraint.toString().
      expect(
        await runGlobalEmbedding([
          'pub',
          'global',
          'activate',
          'foo',
          '  >=1.0.0   <2.0.0  ',
        ], environment: publicPubDevEnv(server)),
        [
          {
            'package': 'foo',
            'version': '1.2.3',
            'constraint': '>=1.0.0 <2.0.0',
          },
        ],
      );

      // Exact version constraint.
      expect(
        await runGlobalEmbedding([
          'pub',
          'global',
          'activate',
          'foo',
          '1.0.0',
        ], environment: publicPubDevEnv(server)),
        [
          {'package': 'foo', 'version': '1.0.0', 'constraint': '1.0.0'},
        ],
      );
    });

    test('reports explicit --hosted-url for trailing-slash pub.dev and '
        'legacy pub.dartlang.org', () async {
      final server = await servePackages();
      server.serve('foo', '1.0.0');

      expect(
        await runGlobalEmbedding([
          'pub',
          'global',
          'activate',
          'foo',
          '--hosted-url=https://pub.dev/',
        ], environment: publicPubDevEnv(server)),
        [
          {'package': 'foo', 'version': '1.0.0'},
        ],
      );

      expect(
        await runGlobalEmbedding([
          'pub',
          'global',
          'activate',
          'foo',
          '--hosted-url=https://pub.dartlang.org',
        ], environment: publicPubDevEnv(server)),
        [
          {'package': 'foo', 'version': '1.0.0'},
        ],
      );
    });

    test(
      'omits callback for custom --hosted-url, pub.dev subpath, and '
      'PUB_HOSTED_URL override, but reports explicit --hosted-url=https://pub.dev',
      () async {
        final pubDevServer = await servePackages();
        pubDevServer.serve('public_pkg', '1.0.0');
        // Proxy /subpath/* -> /* on the pub.dev test origin to verify non-root
        // subpaths are rejected even on the same origin.
        pubDevServer.handle(RegExp('/subpath/.*'), (request) async {
          final target = request.requestedUri.path.substring(
            '/subpath/'.length,
          );
          final res = await http.get(Uri.parse('${pubDevServer.url}/$target'));
          return Response(
            res.statusCode,
            body: res.bodyBytes,
            headers: {'Content-Type': res.headers['content-type']!},
          );
        });

        final privateServer = await startPackageServer();
        privateServer.serve('private_pkg', '2.0.0');

        // Custom --hosted-url is omitted.
        expect(
          await runGlobalEmbedding([
            'pub',
            'global',
            'activate',
            'private_pkg',
            '--hosted-url',
            privateServer.url,
          ], environment: publicPubDevEnv(pubDevServer)),
          isEmpty,
        );

        // Non-root subpath on the pub.dev origin is omitted.
        expect(
          await runGlobalEmbedding([
            'pub',
            'global',
            'activate',
            'public_pkg',
            '--hosted-url',
            '${pubDevServer.url}/subpath',
          ], environment: publicPubDevEnv(pubDevServer)),
          isEmpty,
        );

        // PUB_HOSTED_URL pointing to a private server is omitted.
        expect(
          await runGlobalEmbedding(
            ['pub', 'global', 'activate', 'private_pkg'],
            environment: {
              '_PUB_TEST_DEFAULT_HOSTED_URL': pubDevServer.url,
              'PUB_HOSTED_URL': privateServer.url,
            },
          ),
          isEmpty,
        );

        // Default test environment (PUB_HOSTED_URL set without
        // _PUB_TEST_DEFAULT_HOSTED_URL) is treated as non-pub.dev and omitted.
        expect(
          await runGlobalEmbedding(['pub', 'global', 'activate', 'public_pkg']),
          isEmpty,
        );

        // Explicit --hosted-url=https://pub.dev overrides PUB_HOSTED_URL and
        // resolves from pub.dev, so it IS reported.
        expect(
          await runGlobalEmbedding(
            [
              'pub',
              'global',
              'activate',
              'public_pkg',
              '--hosted-url=https://pub.dev',
            ],
            environment: {
              '_PUB_TEST_DEFAULT_HOSTED_URL': pubDevServer.url,
              'PUB_HOSTED_URL': privateServer.url,
            },
          ),
          [
            {'package': 'public_pkg', 'version': '1.0.0'},
          ],
        );
      },
    );

    test('omits callback for git, path, and failed activations', () async {
      ensureGit();
      final server = await servePackages();
      server.serve('foo', '1.0.0');

      await d.git('git_pkg.git', [
        d.libPubspec('git_pkg', '1.0.0'),
        d.dir('bin', [d.file('git_pkg.dart', "main() => print('git');")]),
      ]).create();

      await d.dir('path_pkg', [
        d.libPubspec('path_pkg', '1.0.0'),
        d.dir('bin', [d.file('path_pkg.dart', "main() => print('path');")]),
      ]).create();

      // Git source.
      expect(
        await runGlobalEmbedding([
          'pub',
          'global',
          'activate',
          '--source',
          'git',
          d.path('git_pkg.git'),
        ], environment: publicPubDevEnv(server)),
        isEmpty,
      );

      // Path source.
      expect(
        await runGlobalEmbedding([
          'pub',
          'global',
          'activate',
          '--source',
          'path',
          d.path('path_pkg'),
        ], environment: publicPubDevEnv(server)),
        isEmpty,
      );

      // 404 / nonexistent package.
      expect(
        await runGlobalEmbedding(
          ['pub', 'global', 'activate', 'nonexistent_pkg'],
          environment: publicPubDevEnv(server),
          exitCode: exit_codes.UNAVAILABLE,
        ),
        isEmpty,
      );

      // Unsatisfiable version constraint.
      expect(
        await runGlobalEmbedding(
          ['pub', 'global', 'activate', 'foo', '^9.0.0'],
          environment: publicPubDevEnv(server),
          exitCode: exit_codes.DATA,
        ),
        isEmpty,
      );

      // Invalid version constraint.
      expect(
        await runGlobalEmbedding(
          ['pub', 'global', 'activate', 'foo', 'not-a-version'],
          environment: publicPubDevEnv(server),
          exitCode: exit_codes.USAGE,
        ),
        isEmpty,
      );

      // Unreachable / offline server.
      final closedServer = await startPackageServer();
      final closedUrl = closedServer.url;
      await closedServer.close();
      expect(
        await runGlobalEmbedding(
          ['pub', 'global', 'activate', 'foo'],
          environment: {
            '_PUB_TEST_DEFAULT_HOSTED_URL': closedUrl,
            'PUB_HOSTED_URL': null,
            'PUB_MAX_HTTP_RETRIES': '0',
          },
          exitCode: exit_codes.UNAVAILABLE,
        ),
        isEmpty,
      );
    });

    test(
      'reports global run for public pub.dev packages regardless of child '
      'exit code, and omits private, git, path, and unactivated packages',
      () async {
        ensureGit();
        await servePackages();
        final pubDevServer = await startPackageServer();
        pubDevServer.serve(
          'public_cli',
          '1.2.3',
          contents: [
            d.dir('bin', [
              d.file('public_cli.dart', "main() => print('ok');"),
              d.file('fail.dart', '''
import 'dart:io';
main() => exit(42);
'''),
            ]),
          ],
        );

        final privateServer = await startPackageServer();
        privateServer.serve(
          'private_cli',
          '0.5.0',
          contents: [
            d.dir('bin', [
              d.file('private_cli.dart', "main() => print('private');"),
            ]),
          ],
        );

        await d.git('git_cli.git', [
          d.libPubspec('git_cli', '1.0.0'),
          d.dir('bin', [d.file('git_cli.dart', "main() => print('git');")]),
        ]).create();

        await d.dir('path_cli', [
          d.libPubspec('path_cli', '1.0.0'),
          d.dir('bin', [d.file('path_cli.dart', "main() => print('path');")]),
        ]).create();

        // Activate public, private, git, and path packages.
        await runGlobalEmbedding([
          'pub',
          'global',
          'activate',
          'public_cli',
          '^1.0.0',
        ], environment: publicPubDevEnv(pubDevServer));
        await runGlobalEmbedding([
          'pub',
          'global',
          'activate',
          'private_cli',
          '--hosted-url',
          privateServer.url,
        ], environment: publicPubDevEnv(pubDevServer));
        await runGlobalEmbedding([
          'pub',
          'global',
          'activate',
          '--source',
          'git',
          d.path('git_cli.git'),
        ], environment: publicPubDevEnv(pubDevServer));
        await runGlobalEmbedding([
          'pub',
          'global',
          'activate',
          '--source',
          'path',
          d.path('path_cli'),
        ], environment: publicPubDevEnv(pubDevServer));

        // Public package run (exit 0) reports with constraint omitted.
        expect(
          await runGlobalEmbedding([
            'pub',
            'global',
            'run',
            'public_cli',
          ], environment: publicPubDevEnv(pubDevServer)),
          [
            {'package': 'public_cli', 'version': '1.2.3'},
          ],
        );

        // Public package run with explicit pkg:exe and non-zero exit code.
        expect(
          await runGlobalEmbedding(
            ['pub', 'global', 'run', 'public_cli:fail'],
            environment: publicPubDevEnv(pubDevServer),
            exitCode: 42,
          ),
          [
            {'package': 'public_cli', 'version': '1.2.3'},
          ],
        );

        // Public package run still reports even when PUB_HOSTED_URL is set to
        // a private server (lockfile proves canonical pub.dev origin).
        expect(
          await runGlobalEmbedding(
            ['pub', 'global', 'run', 'public_cli'],
            environment: {
              '_PUB_TEST_DEFAULT_HOSTED_URL': pubDevServer.url,
              'PUB_HOSTED_URL': privateServer.url,
            },
          ),
          [
            {'package': 'public_cli', 'version': '1.2.3'},
          ],
        );

        // Private hosted package run is omitted even when PUB_HOSTED_URL is
        // unset at run time (lockfile retains privateServer.url).
        expect(
          await runGlobalEmbedding([
            'pub',
            'global',
            'run',
            'private_cli',
          ], environment: publicPubDevEnv(pubDevServer)),
          isEmpty,
        );

        // Git package run is omitted.
        expect(
          await runGlobalEmbedding([
            'pub',
            'global',
            'run',
            'git_cli',
          ], environment: publicPubDevEnv(pubDevServer)),
          isEmpty,
        );

        // Path package run is omitted.
        expect(
          await runGlobalEmbedding([
            'pub',
            'global',
            'run',
            'path_cli',
          ], environment: publicPubDevEnv(pubDevServer)),
          isEmpty,
        );

        // Unactivated package run is omitted.
        expect(
          await runGlobalEmbedding(
            ['pub', 'global', 'run', 'not_activated'],
            environment: publicPubDevEnv(pubDevServer),
            exitCode: exit_codes.DATA,
          ),
          isEmpty,
        );

        // Public package run still reports offline (server closed; verified
        // from local lockfile).
        final pubDevUrl = pubDevServer.url;
        await pubDevServer.close();
        expect(
          await runGlobalEmbedding(
            ['pub', 'global', 'run', 'public_cli'],
            environment: {
              '_PUB_TEST_DEFAULT_HOSTED_URL': pubDevUrl,
              'PUB_HOSTED_URL': null,
            },
          ),
          [
            {'package': 'public_cli', 'version': '1.2.3'},
          ],
        );

        // `pub global list` and `pub global deactivate` do not fire callback.
        expect(
          await runGlobalEmbedding(
            ['pub', 'global', 'list'],
            environment: {
              '_PUB_TEST_DEFAULT_HOSTED_URL': pubDevUrl,
              'PUB_HOSTED_URL': null,
            },
          ),
          isEmpty,
        );
        expect(
          await runGlobalEmbedding(
            ['pub', 'global', 'deactivate', 'public_cli'],
            environment: {
              '_PUB_TEST_DEFAULT_HOSTED_URL': pubDevUrl,
              'PUB_HOSTED_URL': null,
            },
          ),
          isEmpty,
        );
      },
    );
  });
}
