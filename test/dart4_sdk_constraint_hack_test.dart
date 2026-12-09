// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

@TestOn('vm')
library;

import 'package:pub/src/exit_codes.dart';
import 'package:test/test.dart';

import 'descriptor.dart' as d;
import 'test_pub.dart';

void main() {
  test('The bound of ">=2.19.0 <4.0.0" is not modified', () async {
    await d.dir(appPath, [
      d.pubspec({
        'name': 'myapp',
        'environment': {'sdk': '>=2.19.0 <4.0.0'},
      }),
    ]).create();

    await pubGet(
      error: '''
The lower bound of "sdk: '>=2.19.0 <4.0.0'" must be 3.0.0
or higher.

The current Dart SDK (4.5.0) only supports language versions 3.0 and higher.

For details, see https://dart.dev/resources/dart-3-migration
''',
      environment: {'_PUB_TEST_SDK_VERSION': '4.5.0'},
      exitCode: DATA,
    );
  });

  test('The bound of ">=2.19.0 <5.0.0" is '
      'rejected in root on Dart 4', () async {
    await d.dir(appPath, [
      d.pubspec({
        'name': 'myapp',
        'environment': {'sdk': '>=2.19.0 <5.0.0'},
      }),
    ]).create();

    await pubGet(
      error: contains(
        'The current Dart SDK (4.5.0) only supports language versions 3.0 and '
        'higher.',
      ),
      environment: {'_PUB_TEST_SDK_VERSION': '4.5.0'},
      exitCode: DATA,
    );
  });

  test(
    'Root error on Dart 4 displays original constraint for <3.0.0',
    () async {
      await d.dir(appPath, [
        d.pubspec({
          'name': 'myapp',
          'environment': {'sdk': '>=2.12.0 <3.0.0'},
        }),
      ]).create();

      await pubGet(
        error: contains(
          'The lower bound of "sdk: \'>=2.12.0 <3.0.0\'" must be 3.0.0',
        ),
        environment: {'_PUB_TEST_SDK_VERSION': '4.5.0'},
        exitCode: DATA,
      );
    },
  );

  test('The bound of ">=3.0.0 <4.1.0" is not modified', () async {
    await d.dir(appPath, [
      d.pubspec({
        'name': 'myapp',
        'environment': {'sdk': '>=3.0.0 <4.1.0'},
      }),
    ]).create();

    await pubGet(
      error: contains(
        'Because myapp requires SDK version >=3.0.0 <4.1.0, '
        'version solving failed.',
      ),
      environment: {'_PUB_TEST_SDK_VERSION': '4.5.0'},
    );
  });

  test('The bound of ">=3.0.0 <3.999.0" is not modified', () async {
    await d.dir(appPath, [
      d.pubspec({
        'name': 'myapp',
        'environment': {'sdk': '>=3.0.0 <3.999.0'},
      }),
    ]).create();

    await pubGet(
      error: contains(
        'Because myapp requires SDK version >=3.0.0 <3.999.0, '
        'version solving failed.',
      ),
      environment: {'_PUB_TEST_SDK_VERSION': '4.5.0'},
    );
  });

  test('The bound of ">=3.0.0 <4.0.0-0.0" is not modified', () async {
    await d.dir(appPath, [
      d.pubspec({
        'name': 'myapp',
        'environment': {'sdk': '>=3.0.0 <4.0.0-0.0'},
      }),
    ]).create();

    await pubGet(
      error: contains(
        'Because myapp requires SDK version >=3.0.0 <4.0.0-0.0, '
        'version solving failed.',
      ),
      environment: {'_PUB_TEST_SDK_VERSION': '4.5.0'},
    );
  });

  test('The bound of ">=3.0.0 <4.0.0" is modified', () async {
    await d.dir(appPath, [
      d.pubspec({
        'name': 'myapp',
        'environment': {'sdk': '>=3.0.0 <4.0.0'},
      }),
    ]).create();

    await pubGet(environment: {'_PUB_TEST_SDK_VERSION': '4.0.0-alpha'});
    await pubGet(environment: {'_PUB_TEST_SDK_VERSION': '4.5.0'});
    await d
        .file('$appPath/pubspec.lock', contains('dart: ">=3.0.0 <5.0.0"'))
        .validate();
  });

  test('The bound of "^3.5.0" is modified on Dart 4', () async {
    final server = await servePackages();
    server.serve('foo', '1.0.0', sdk: '^3.0.0');

    await d.dir(appPath, [
      d.pubspec({
        'name': 'myapp',
        'environment': {'sdk': '^3.5.0'},
        'dependencies': {'foo': '^1.0.0'},
      }),
    ]).create();

    await pubGet(environment: {'_PUB_TEST_SDK_VERSION': '4.0.0'});
    await d
        .file('$appPath/pubspec.lock', contains('dart: ">=3.5.0 <5.0.0"'))
        .validate();
  });

  test('The bound of ">=3.0.0 <4.0.0-0" is modified', () async {
    // For the upper bound <4.0.0 is treated as <4.0.0-0, so they both have
    // the rewrite applied.
    await d.dir(appPath, [
      d.pubspec({
        'name': 'myapp',
        'environment': {'sdk': '>=3.0.0 <4.0.0-0'},
      }),
    ]).create();

    await pubGet(environment: {'_PUB_TEST_SDK_VERSION': '4.5.0'});
  });

  test('The bound of ">=3.0.0-dev <4.0.0" is modified', () async {
    await d.dir(appPath, [
      d.pubspec({
        'name': 'myapp',
        'environment': {'sdk': '>=3.0.0-dev <4.0.0'},
      }),
    ]).create();

    await pubGet(environment: {'_PUB_TEST_SDK_VERSION': '4.5.0'});
  });

  test('The bound of ">=4.0.0-dev <4.0.0" is not modified', () async {
    // When the lower bound is a dev release of 4.0.0 the upper bound is treated
    // literally, and not converted to 4.0.0-0, therefore the rewrite to 5.0.0
    // doesn't happen.
    await d.dir(appPath, [
      d.pubspec({
        'name': 'myapp',
        'environment': {'sdk': '>=4.0.0-dev <4.0.0'},
      }),
    ]).create();

    await pubGet(
      environment: {'_PUB_TEST_SDK_VERSION': '4.5.0'},
      error: contains(
        'Because myapp requires SDK version >=4.0.0-dev <4.0.0, '
        'version solving failed.',
      ),
    );
  });

  test('The bound of ">=3.0.0 <4.0.0" is not '
      'compatible with prereleases of dart 5', () async {
    await d.dir(appPath, [
      d.pubspec({
        'name': 'myapp',
        'environment': {'sdk': '>=3.0.0 <4.0.0'},
      }),
    ]).create();

    await pubGet(
      environment: {'_PUB_TEST_SDK_VERSION': '5.0.0-alpha'},
      error: contains(
        'Because myapp requires SDK version >=3.0.0 <5.0.0, '
        'version solving failed.',
      ),
    );
  });

  test('When a dependency has a pre-3.0 constraint (<4.0.0), a helpful hint is '
      'given on Dart 4', () async {
    await d
        .appDir(
          dependencies: {'foo': 'any'},
          pubspec: {
            'environment': {'sdk': '^3.0.0'},
          },
        )
        .create();
    final server = await servePackages();

    server.serve(
      'foo',
      '1.0.0',
      pubspec: {
        'environment': {'sdk': '>=2.19.0 <4.0.0'},
      },
    );
    await pubGet(
      environment: {'_PUB_TEST_SDK_VERSION': '4.0.0'},
      error: allOf(
        contains(
          'Because myapp depends on foo any which requires SDK version '
          '>=2.19.0 <4.0.0 (pre-3.0 language version), version solving '
          'failed.',
        ),
        contains(
          'The lower bound of "sdk: \'>=2.19.0 <4.0.0\'" must be 3.0.0 or '
          'higher.\n'
          'Dart 4.0 dropped support for pre-3.0 language versions.\n'
          'For details, see https://dart.dev/resources/dart-3-migration',
        ),
      ),
    );
  });

  test('When a dependency has a pre-3.0 constraint (<5.0.0), it still fails '
      'with a helpful hint on Dart 4', () async {
    await d
        .appDir(
          dependencies: {'foo': 'any'},
          pubspec: {
            'environment': {'sdk': '^3.0.0'},
          },
        )
        .create();
    final server = await servePackages();

    server.serve(
      'foo',
      '1.0.0',
      pubspec: {
        'environment': {'sdk': '>=2.19.0 <5.0.0'},
      },
    );
    await pubGet(
      environment: {'_PUB_TEST_SDK_VERSION': '4.0.0'},
      error: allOf(
        contains(
          'Because myapp depends on foo any which requires SDK version '
          '>=2.19.0 <5.0.0 (pre-3.0 language version), version solving '
          'failed.',
        ),
        contains(
          'The lower bound of "sdk: \'>=2.19.0 <5.0.0\'" must be 3.0.0 or '
          'higher.',
        ),
      ),
    );
  });

  test('When a dependency has a pre-2.12 constraint, Dart 4 gives the pre-3.0 '
      'hint', () async {
    await d
        .appDir(
          dependencies: {'foo': 'any'},
          pubspec: {
            'environment': {'sdk': '^3.0.0'},
          },
        )
        .create();
    final server = await servePackages();

    server.serve(
      'foo',
      '1.0.0',
      pubspec: {
        'environment': {'sdk': '>=2.10.0 <3.0.0'},
      },
    );
    await pubGet(
      environment: {'_PUB_TEST_SDK_VERSION': '4.0.0'},
      error: allOf(
        contains('(pre-3.0 language version)'),
        contains(
          'The lower bound of "sdk: \'>=2.10.0 <3.0.0\'" must be 3.0.0 or '
          'higher.',
        ),
      ),
    );
  });

  test(
    'Mixed incompatible dependency versions do not falsely claim pre-3.0',
    () async {
      await d
          .appDir(
            dependencies: {'foo': 'any'},
            pubspec: {
              'environment': {'sdk': '^3.0.0'},
            },
          )
          .create();
      final server = await servePackages();

      server.serve(
        'foo',
        '1.0.0',
        pubspec: {
          'environment': {'sdk': '>=2.19.0 <4.0.0'},
        },
      );
      server.serve(
        'foo',
        '2.0.0',
        pubspec: {
          'environment': {'sdk': '>=4.5.0 <5.0.0'},
        },
      );
      await pubGet(
        environment: {'_PUB_TEST_SDK_VERSION': '4.0.0'},
        error: allOf(
          contains('SDK version >=2.19.0 <4.0.0 or >=4.5.0 <5.0.0'),
          isNot(contains('pre-3.0 language version')),
        ),
      );
    },
  );

  test('Rewrite only happens after Dart 4', () async {
    await d.dir(appPath, [
      d.pubspec({
        'name': 'myapp',
        'environment': {'sdk': '>=3.15.1 <4.0.0'},
      }),
    ]).create();

    await pubGet(
      error: contains(
        'Because myapp requires SDK version >=3.15.1 <4.0.0, '
        'version solving failed.',
      ),
      environment: {'_PUB_TEST_SDK_VERSION': '3.15.0'},
    );
  });

  test('pub global activate succeeds on Dart 4 for ^3.0.0 package', () async {
    final server = await servePackages();
    server.serve(
      'foo',
      '1.0.0',
      sdk: '^3.0.0',
      contents: [
        d.dir('bin', [d.file('script.dart', "main() => print('ok');")]),
      ],
    );

    await runPub(
      environment: {'_PUB_TEST_SDK_VERSION': '4.0.0'},
      args: ['global', 'activate', 'foo'],
    );
  });
}
