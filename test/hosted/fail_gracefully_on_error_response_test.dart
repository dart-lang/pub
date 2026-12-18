// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

@TestOn('vm')
library;

import 'dart:convert';

import 'package:pub/src/exit_codes.dart' as exit_codes;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../descriptor.dart' as d;
import '../test_pub.dart';

Response _jsonErrorResponse(
  int statusCode,
  String message, {
  String contentType = 'application/json',
  Map<String, String> extraHeaders = const {},
}) {
  return Response(
    statusCode,
    body: utf8.encode(
      jsonEncode({
        'error': {'message': message},
      }),
    ),
    headers: {'content-type': contentType, ...extraHeaders},
  );
}

Response _versionListingResponse(
  String name,
  String version,
  String archiveUrl,
) {
  return Response.ok(
    jsonEncode({
      'name': name,
      'versions': [
        {
          'version': version,
          'archive_url': archiveUrl,
          'pubspec': {
            'name': name,
            'version': version,
            'environment': {'sdk': '^3.0.0'},
          },
        },
      ],
    }),
    headers: {'content-type': 'application/vnd.pub.v2+json'},
  );
}

// `dart:io`'s `HttpServer` (used by `shelf_io`) has no entry for 429 in its
// default reason-phrase table and emits "Status 429".
void main() {
  group('version listing errors', () {
    test('shows final 429 error.message after retries', () async {
      final server = await servePackages();
      var attempts = 0;
      server.handle('/api/packages/foo', (request) {
        attempts++;
        return _jsonErrorResponse(
          429,
          attempts == 1
              ? 'First attempt message.'
              : 'Monthly download limit exceeded for your plan.',
          extraHeaders: {'retry-after': '7'},
        );
      });
      await d.appDir(dependencies: {'foo': '1.2.3'}).create();

      await pubGet(
        environment: {'PUB_MAX_HTTP_RETRIES': '2'},
        error:
            '429 Status 429 trying to find package foo at '
            '${server.url}.\n'
            'Message from server: Monthly download limit exceeded for your '
            'plan.',
        exitCode: exit_codes.UNAVAILABLE,
      );
      expect(attempts, 2);
    });

    for (final contentType in [
      'application/vnd.pub.v2+json',
      'application/json; charset="utf-8"',
    ]) {
      test('accepts $contentType', () async {
        final server = await servePackages();
        server.handle(
          '/api/packages/foo',
          (request) => _jsonErrorResponse(
            429,
            'Rate limit reached.',
            contentType: contentType,
          ),
        );
        await d.appDir(dependencies: {'foo': '1.2.3'}).create();

        await pubGet(
          environment: {'PUB_MAX_HTTP_RETRIES': '1'},
          error:
              '429 Status 429 trying to find package foo at '
              '${server.url}.\n'
              'Message from server: Rate limit reached.',
          exitCode: exit_codes.UNAVAILABLE,
        );
      });
    }

    test(
      'shows error.message for other 4xx responses without retrying',
      () async {
        final server = await servePackages();
        var attempts = 0;
        server.handle('/api/packages/foo', (request) {
          attempts++;
          return _jsonErrorResponse(402, 'Please upgrade your plan.');
        });
        await d.appDir(dependencies: {'foo': '1.2.3'}).create();

        await pubGet(
          environment: {'PUB_MAX_HTTP_RETRIES': '3'},
          error:
              '402 Payment Required trying to find package foo at '
              '${server.url}.\n'
              'Message from server: Please upgrade your plan.',
          exitCode: exit_codes.UNAVAILABLE,
        );
        expect(attempts, 1);
      },
    );

    test('does not show error.message for 5xx responses', () async {
      final server = await servePackages();
      server.handle(
        '/api/packages/foo',
        (request) => _jsonErrorResponse(500, 'Internal stack trace.'),
      );
      await d.appDir(dependencies: {'foo': '1.2.3'}).create();

      await pubGet(
        environment: {'PUB_MAX_HTTP_RETRIES': '1'},
        error:
            '500 Internal Server Error trying to find package foo at '
            '${server.url}.',
        exitCode: exit_codes.UNAVAILABLE,
      );
    });

    test('keeps 404 output unchanged when error.message is present', () async {
      final server = await servePackages();
      server.handle(
        '/api/packages/foo',
        (request) => _jsonErrorResponse(404, 'Custom not found.'),
      );
      await d.appDir(dependencies: {'foo': '1.2.3'}).create();

      await pubGet(
        error: allOf(
          contains('could not find package foo at ${server.url}'),
          isNot(contains('Custom not found.')),
          isNot(contains('Message from server:')),
        ),
        exitCode: exit_codes.UNAVAILABLE,
      );
    });

    test('falls back cleanly for malformed or non-JSON bodies', () async {
      final server = await servePackages();
      await d.appDir(dependencies: {'foo': '1.2.3'}).create();

      for (final response in [
        Response(
          429,
          body: '{not valid json',
          headers: {'content-type': 'application/json'},
        ),
        Response(
          429,
          body: jsonEncode({
            'error': {'code': 'RateLimit'},
          }),
          headers: {'content-type': 'application/json'},
        ),
        Response(
          429,
          body: jsonEncode({
            'error': {'message': '   '},
          }),
          headers: {'content-type': 'application/json'},
        ),
        Response(
          429,
          body: '<html>Rate limited</html>',
          headers: {'content-type': 'text/html'},
        ),
      ]) {
        server.handle('/api/packages/foo', (request) => response);
        await pubGet(
          environment: {'PUB_MAX_HTTP_RETRIES': '1'},
          error:
              '429 Status 429 trying to find package foo at '
              '${server.url}.',
          exitCode: exit_codes.UNAVAILABLE,
        );
      }
    });

    test('sanitizes control characters and truncates long messages', () async {
      final server = await servePackages();
      await d.appDir(dependencies: {'foo': '1.2.3'}).create();

      server.handle(
        '/api/packages/foo',
        (request) => _jsonErrorResponse(429, 'Limit\x1b[31m hit\nline2\x7fend'),
      );
      await pubGet(
        environment: {'PUB_MAX_HTTP_RETRIES': '1'},
        error:
            '429 Status 429 trying to find package foo at '
            '${server.url}.\n'
            'Message from server: Limit [31m hit line2 end',
        exitCode: exit_codes.UNAVAILABLE,
      );

      server.handle(
        '/api/packages/foo',
        (request) => _jsonErrorResponse(429, 'x' * 2000),
      );
      await pubGet(
        environment: {'PUB_MAX_HTTP_RETRIES': '1'},
        error:
            '429 Status 429 trying to find package foo at '
            '${server.url}.\n'
            'Message from server: ${'x' * 1024}',
        exitCode: exit_codes.UNAVAILABLE,
      );
    });

    test('ignores error.message after cross-origin redirect', () async {
      final server = await servePackages();
      final otherServer = await startPackageServer();
      server.handle(
        '/api/packages/foo',
        (request) => Response.found('${otherServer.url}/api/packages/foo'),
      );
      otherServer.handle(
        '/api/packages/foo',
        (request) => _jsonErrorResponse(429, 'From another origin.'),
      );
      await d.appDir(dependencies: {'foo': '1.2.3'}).create();

      await pubGet(
        environment: {'PUB_MAX_HTTP_RETRIES': '1'},
        error:
            '429 Status 429 trying to find package foo at '
            '${server.url}.',
        exitCode: exit_codes.UNAVAILABLE,
      );
    });
  });

  group('archive download errors', () {
    test('shows download wording and final 429 error.message', () async {
      final server = await servePackages();
      server.serve('foo', '1.2.3');
      var attempts = 0;
      server.handle('/packages/foo/versions/1.2.3.tar.gz', (request) {
        attempts++;
        return _jsonErrorResponse(
          429,
          attempts == 1 ? 'First attempt.' : 'Monthly download limit exceeded.',
        );
      });
      await d.appDir(dependencies: {'foo': '1.2.3'}).create();

      await pubGet(
        environment: {'PUB_MAX_HTTP_RETRIES': '2'},
        error:
            '429 Status 429 trying to download package foo 1.2.3 from '
            '${server.url}.\n'
            'Message from server: Monthly download limit exceeded.',
        exitCode: exit_codes.UNAVAILABLE,
      );
      expect(attempts, 2);
    });

    test(
      'shows error.message for same-origin archive outside path prefix',
      () async {
        final server = await startPackageServer();
        final hostedUrl = '${server.url}/pub/';
        server.handle(
          '/pub/api/packages/foo',
          (request) => _versionListingResponse(
            'foo',
            '1.2.3',
            '${server.url}/blob/foo-1.2.3.tar.gz',
          ),
        );
        server.handle(
          '/blob/foo-1.2.3.tar.gz',
          (request) => _jsonErrorResponse(429, 'Quota exceeded.'),
        );
        await d
            .appDir(
              dependencies: {
                'foo': {'hosted': hostedUrl, 'version': '1.2.3'},
              },
            )
            .create();

        await pubGet(
          environment: {'PUB_MAX_HTTP_RETRIES': '1'},
          error:
              '429 Status 429 trying to download package foo 1.2.3 from '
              '$hostedUrl.\n'
              'Message from server: Quota exceeded.',
          exitCode: exit_codes.UNAVAILABLE,
        );
      },
    );

    test('ignores oversized streamed archive error body', () async {
      final server = await servePackages();
      server.serve('foo', '1.2.3');
      final oversized = utf8.encode(
        jsonEncode({
          'error': {'message': 'a' * (20 * 1024)},
        }),
      );
      server.handle('/packages/foo/versions/1.2.3.tar.gz', (request) {
        return Response(
          429,
          body: Stream<List<int>>.fromIterable([
            oversized.sublist(0, 10 * 1024),
            oversized.sublist(10 * 1024),
          ]),
          headers: {'content-type': 'application/json'},
        );
      });
      await d.appDir(dependencies: {'foo': '1.2.3'}).create();

      await pubGet(
        environment: {'PUB_MAX_HTTP_RETRIES': '1'},
        error:
            '429 Status 429 trying to download package foo 1.2.3 from '
            '${server.url}.',
        exitCode: exit_codes.UNAVAILABLE,
      );
    });

    test('ignores error.message from cross-origin archive_url', () async {
      final server = await servePackages();
      final archiveServer = await startPackageServer();
      server.handle(
        '/api/packages/foo',
        (request) => _versionListingResponse(
          'foo',
          '1.2.3',
          '${archiveServer.url}/foo-1.2.3.tar.gz?sig=secret-token',
        ),
      );
      archiveServer.handle(
        '/foo-1.2.3.tar.gz',
        (request) => _jsonErrorResponse(429, 'Third-party error.'),
      );
      await d.appDir(dependencies: {'foo': '1.2.3'}).create();

      await pubGet(
        environment: {'PUB_MAX_HTTP_RETRIES': '1'},
        error:
            '429 Status 429 trying to download package foo 1.2.3 from '
            '${server.url}.',
        exitCode: exit_codes.UNAVAILABLE,
      );
    });

    test('shows error.message after same-origin redirect', () async {
      final server = await servePackages();
      server.serve('foo', '1.2.3');
      server.handle(
        '/packages/foo/versions/1.2.3.tar.gz',
        (request) => Response.found('${server.url}/redirected.tar.gz'),
      );
      server.handle(
        '/redirected.tar.gz',
        (request) => _jsonErrorResponse(429, 'Same-origin redirect message.'),
      );
      await d.appDir(dependencies: {'foo': '1.2.3'}).create();

      await pubGet(
        environment: {'PUB_MAX_HTTP_RETRIES': '1'},
        error:
            '429 Status 429 trying to download package foo 1.2.3 from '
            '${server.url}.\n'
            'Message from server: Same-origin redirect message.',
        exitCode: exit_codes.UNAVAILABLE,
      );
    });

    test('ignores error.message after cross-origin redirect', () async {
      final server = await servePackages();
      final archiveServer = await startPackageServer();
      server.serve('foo', '1.2.3');
      server.handle(
        '/packages/foo/versions/1.2.3.tar.gz',
        (request) => Response.found('${archiveServer.url}/foo-1.2.3.tar.gz'),
      );
      archiveServer.handle(
        '/foo-1.2.3.tar.gz',
        (request) => _jsonErrorResponse(429, 'Redirected third-party error.'),
      );
      await d.appDir(dependencies: {'foo': '1.2.3'}).create();

      await pubGet(
        environment: {'PUB_MAX_HTTP_RETRIES': '1'},
        error:
            '429 Status 429 trying to download package foo 1.2.3 from '
            '${server.url}.',
        exitCode: exit_codes.UNAVAILABLE,
      );
    });

    test(
      'ignores error.message after cross-origin then relative redirect',
      () async {
        final server = await servePackages();
        final archiveServer = await startPackageServer();
        server.serve('foo', '1.2.3');
        server.handle(
          '/packages/foo/versions/1.2.3.tar.gz',
          (request) => Response.found('${archiveServer.url}/hop'),
        );
        archiveServer.handle('/hop', (request) => Response.found('/final'));
        archiveServer.handle(
          '/final',
          (request) =>
              _jsonErrorResponse(429, 'Relative hop third-party error.'),
        );
        await d.appDir(dependencies: {'foo': '1.2.3'}).create();

        await pubGet(
          environment: {'PUB_MAX_HTTP_RETRIES': '1'},
          error:
              '429 Status 429 trying to download package foo 1.2.3 from '
              '${server.url}.',
          exitCode: exit_codes.UNAVAILABLE,
        );
      },
    );
  });
}
