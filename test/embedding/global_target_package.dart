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
    Map<String, String?> publicPubDevEnv(String defaultHostedUrl) => {
      '_PUB_TEST_DEFAULT_HOSTED_URL': defaultHostedUrl,
      'PUB_HOSTED_URL': null,
    };

    Future<List<Map<String, Object?>>> runGlobal(
      List<String> args, {
      String? defaultHostedUrl,
      Map<String, String?>? environment,
      dynamic exitCode = 0,
    }) async {
      final recordFile = File(
        p.join(d.sandbox, 'global_target_packages.jsonl'),
      );
      if (recordFile.existsSync()) recordFile.deleteSync();
      await runEmbeddingToBuffer(
        ['pub', 'global', ...args],
        StringBuffer(),
        environment: {
          '_PUB_TEST_GLOBAL_TARGET_PACKAGE_FILE': recordFile.path,
          if (defaultHostedUrl != null) ...publicPubDevEnv(defaultHostedUrl),
          ...?environment,
        },
        exitCode: exitCode,
      );
      if (!recordFile.existsSync()) return const [];
      return [
        for (final line in recordFile.readAsLinesSync())
          if (line.trim().isNotEmpty) jsonDecode(line) as Map<String, Object?>,
      ];
    }

    Future<void> expectGlobal(
      List<String> args,
      Object expected, {
      String? defaultHostedUrl,
      Map<String, String?>? environment,
      dynamic exitCode = 0,
    }) async {
      expect(
        await runGlobal(
          args,
          defaultHostedUrl: defaultHostedUrl,
          environment: environment,
          exitCode: exitCode,
        ),
        expected,
        reason: 'pub global ${args.join(' ')}',
      );
    }

    test('reports public pub.dev global activate with omitted, any, and '
        'explicit canonical constraints, including re-activation', () async {
      final server = await servePackages();
      server
        ..serve('foo', '1.0.0')
        ..serve('foo', '1.2.3')
        ..serve('foo', '2.0.0');

      final cases = <(List<String>, Map<String, Object?>)>[
        // Omitted constraint and explicit `any` both omit constraint field.
        (['foo'], {'package': 'foo', 'version': '2.0.0'}),
        (['foo', 'any'], {'package': 'foo', 'version': '2.0.0'}),
        // Explicit caret constraint, and re-activation at same version.
        (
          ['foo', '^1.0.0'],
          {'package': 'foo', 'version': '1.2.3', 'constraint': '^1.0.0'},
        ),
        (
          ['foo', '^1.0.0'],
          {'package': 'foo', 'version': '1.2.3', 'constraint': '^1.0.0'},
        ),
        // Extra whitespace is canonicalized via VersionConstraint.toString().
        (
          ['foo', '  >=1.0.0   <2.0.0  '],
          {
            'package': 'foo',
            'version': '1.2.3',
            'constraint': '>=1.0.0 <2.0.0',
          },
        ),
        // Exact version constraint.
        (
          ['foo', '1.0.0'],
          {'package': 'foo', 'version': '1.0.0', 'constraint': '1.0.0'},
        ),
      ];

      for (final (args, expected) in cases) {
        await expectGlobal(
          ['activate', ...args],
          [expected],
          defaultHostedUrl: server.url,
        );
      }
    });

    test('reports explicit --hosted-url for trailing-slash pub.dev and '
        'legacy pub.dartlang.org', () async {
      final server = await servePackages();
      server.serve('foo', '1.0.0');

      for (final hostedUrl in [
        'https://pub.dev/',
        'https://pub.dartlang.org',
      ]) {
        await expectGlobal(
          ['activate', 'foo', '--hosted-url=$hostedUrl'],
          [
            {'package': 'foo', 'version': '1.0.0'},
          ],
          defaultHostedUrl: server.url,
        );
      }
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

        final privateOverrideEnv = {'PUB_HOSTED_URL': privateServer.url};
        final cases = <(List<String>, String?, Map<String, String?>?, Object)>[
          // Custom --hosted-url is omitted.
          (
            ['private_pkg', '--hosted-url', privateServer.url],
            pubDevServer.url,
            null,
            isEmpty,
          ),
          // Non-root subpath on the pub.dev origin is omitted.
          (
            ['public_pkg', '--hosted-url', '${pubDevServer.url}/subpath'],
            pubDevServer.url,
            null,
            isEmpty,
          ),
          // PUB_HOSTED_URL pointing to a private server is omitted.
          (['private_pkg'], pubDevServer.url, privateOverrideEnv, isEmpty),
          // Default test environment (PUB_HOSTED_URL set without
          // _PUB_TEST_DEFAULT_HOSTED_URL) is treated as non-pub.dev.
          (['public_pkg'], null, null, isEmpty),
          // Explicit --hosted-url=https://pub.dev overrides PUB_HOSTED_URL
          // and resolves from pub.dev, so it IS reported.
          (
            ['public_pkg', '--hosted-url=https://pub.dev'],
            pubDevServer.url,
            privateOverrideEnv,
            [
              {'package': 'public_pkg', 'version': '1.0.0'},
            ],
          ),
        ];

        for (final (args, defaultUrl, env, expected) in cases) {
          await expectGlobal(
            ['activate', ...args],
            expected,
            defaultHostedUrl: defaultUrl,
            environment: env,
          );
        }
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

      final cases = <(List<String>, int)>[
        // Git and path sources.
        (['--source', 'git', d.path('git_pkg.git')], 0),
        (['--source', 'path', d.path('path_pkg')], 0),
        // 404 / nonexistent package, unsatisfiable, and invalid constraints.
        (['nonexistent_pkg'], exit_codes.UNAVAILABLE),
        (['foo', '^9.0.0'], exit_codes.DATA),
        (['foo', 'not-a-version'], exit_codes.USAGE),
      ];

      for (final (args, exitCode) in cases) {
        await expectGlobal(
          ['activate', ...args],
          isEmpty,
          defaultHostedUrl: server.url,
          exitCode: exitCode,
        );
      }

      // Unreachable / offline server.
      final closedServer = await startPackageServer();
      final closedUrl = closedServer.url;
      await closedServer.close();
      await expectGlobal(
        ['activate', 'foo'],
        isEmpty,
        defaultHostedUrl: closedUrl,
        environment: {'PUB_MAX_HTTP_RETRIES': '0'},
        exitCode: exit_codes.UNAVAILABLE,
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
        for (final args in [
          ['public_cli', '^1.0.0'],
          ['private_cli', '--hosted-url', privateServer.url],
          ['--source', 'git', d.path('git_cli.git')],
          ['--source', 'path', d.path('path_cli')],
        ]) {
          await runGlobal([
            'activate',
            ...args,
          ], defaultHostedUrl: pubDevServer.url);
        }

        const publicCli = [
          {'package': 'public_cli', 'version': '1.2.3'},
        ];
        final runCases = <(List<String>, Object, Map<String, String?>?, int)>[
          // Public run (exit 0), explicit pkg:exe (non-zero exit), and
          // PUB_HOSTED_URL override (lockfile proves pub.dev origin).
          (['public_cli'], publicCli, null, 0),
          (['public_cli:fail'], publicCli, null, 42),
          (['public_cli'], publicCli, {'PUB_HOSTED_URL': privateServer.url}, 0),
          // Private hosted (lockfile retains privateServer.url), git,
          // path, and unactivated packages are omitted.
          (['private_cli'], isEmpty, null, 0),
          (['git_cli'], isEmpty, null, 0),
          (['path_cli'], isEmpty, null, 0),
          (['not_activated'], isEmpty, null, exit_codes.DATA),
        ];

        for (final (args, expected, env, exitCode) in runCases) {
          await expectGlobal(
            ['run', ...args],
            expected,
            defaultHostedUrl: pubDevServer.url,
            environment: env,
            exitCode: exitCode,
          );
        }

        // Offline run still reports from lockfile; list and deactivate omit.
        final pubDevUrl = pubDevServer.url;
        await pubDevServer.close();
        for (final (args, expected) in <(List<String>, Object)>[
          (['run', 'public_cli'], publicCli),
          (['list'], isEmpty),
          (['deactivate', 'public_cli'], isEmpty),
        ]) {
          await expectGlobal(args, expected, defaultHostedUrl: pubDevUrl);
        }
      },
    );
  });
}
