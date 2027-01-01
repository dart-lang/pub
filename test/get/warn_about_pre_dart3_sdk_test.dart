// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

@TestOn('vm')
library;

import 'package:test/test.dart';

import '../descriptor.dart' as d;
import '../test_pub.dart';

void main() {
  test('reports root package with rewritten ^2.19.0 SDK constraint', () async {
    await d.dir(appPath, [
      d.pubspec({
        'name': 'myapp',
        'environment': {'sdk': '^2.19.0'},
      }),
    ]).create();

    await pubGet(
      output: '''
Resolving dependencies...
Downloading packages...
Got dependencies!
`myapp` has Dart SDK constraint `^2.19.0` (language version 2.19).
Dart 4.0 will drop support for pre-3.0 language versions.
Raise `environment.sdk` to at least `3.0.0` (for example, `^3.0.0`).
For details, see https://dart.dev/resources/dart-3-migration
''',
      warning: isEmpty,
    );
  });

  test('reports root package with >=2.19.0 <4.0.0 SDK constraint', () async {
    await d.dir(appPath, [
      d.pubspec({
        'name': 'myapp',
        'environment': {'sdk': '>=2.19.0 <4.0.0'},
      }),
    ]).create();

    await pubGet(
      output: contains(
        '`myapp` has Dart SDK constraint `>=2.19.0 <4.0.0` '
        '(language version 2.19).',
      ),
    );
  });

  test('does not report when root and dependencies are >=3.0.0', () async {
    final server = await servePackages();
    server.serve(
      'foo',
      '1.0.0',
      pubspec: {
        'environment': {'sdk': '^3.0.0'},
      },
    );
    await d
        .appDir(
          dependencies: {'foo': '^1.0.0'},
          pubspec: {
            'environment': {'sdk': '^3.0.0'},
          },
        )
        .create();

    await pubGet(output: isNot(contains('pre-3.0')));
  });

  test('reports direct, dev, and transitive pre-3.0 dependencies', () async {
    final server = await servePackages();
    server
      ..serve(
        'direct_old',
        '1.0.0',
        deps: {'transitive_old': '^1.0.0'},
        pubspec: {
          'environment': {'sdk': '^2.19.0'},
        },
      )
      ..serve(
        'dev_old',
        '1.0.0',
        pubspec: {
          'environment': {'sdk': '>=2.18.0 <4.0.0'},
        },
      )
      ..serve(
        'transitive_old',
        '1.0.0',
        pubspec: {
          'environment': {'sdk': '^2.12.0'},
        },
      );

    await d.dir(appPath, [
      d.pubspec({
        'name': 'myapp',
        'environment': {'sdk': '^3.0.0'},
        'dependencies': {'direct_old': '^1.0.0'},
        'dev_dependencies': {'dev_old': '^1.0.0'},
      }),
    ]).create();

    await pubGet(
      output: contains(
        '2 direct dependencies (dev_old, direct_old) and '
        '1 transitive dependency use pre-3.0 Dart language versions.\n'
        'Dart 4.0 will drop support for pre-3.0 language versions.\n'
        'For details, see https://dart.dev/resources/dart-3-migration',
      ),
    );

    // Offline and --enforce-lockfile still have resolved pubspecs available.
    await pubGet(
      args: ['--offline', '--enforce-lockfile'],
      output: contains(
        '2 direct dependencies (dev_old, direct_old) and '
        '1 transitive dependency use pre-3.0 Dart language versions.',
      ),
    );
  });

  test('reports single direct dependency and caps listed names at 5', () async {
    final server = await servePackages();
    for (final name in ['a', 'b', 'c', 'd', 'e', 'f']) {
      server.serve(
        name,
        '1.0.0',
        pubspec: {
          'environment': {'sdk': '^2.19.0'},
        },
      );
    }

    await d.appDir(dependencies: {'a': '^1.0.0'}).create();
    await pubGet(
      output: contains(
        '1 direct dependency uses a pre-3.0 Dart language version (a).',
      ),
    );

    await d
        .appDir(
          dependencies: {
            for (final name in ['a', 'b', 'c', 'd', 'e', 'f']) name: '^1.0.0',
          },
        )
        .create();
    await pubGet(
      output: contains(
        '6 direct dependencies use pre-3.0 Dart language versions '
        '(a, b, c, d, e, and 1 more).',
      ),
    );
  });

  test('reports transitive-only pre-3.0 dependencies as a count', () async {
    final server = await servePackages();
    server
      ..serve(
        'modern',
        '1.0.0',
        deps: {'legacy_a': '^1.0.0', 'legacy_b': '^1.0.0'},
      )
      ..serve(
        'legacy_a',
        '1.0.0',
        pubspec: {
          'environment': {'sdk': '^2.19.0'},
        },
      )
      ..serve(
        'legacy_b',
        '1.0.0',
        pubspec: {
          'environment': {'sdk': '^2.19.0'},
        },
      );

    await d.appDir(dependencies: {'modern': '^1.0.0'}).create();
    await pubGet();
    await pubGet(
      output: allOf(
        contains(
          '2 transitive dependencies use pre-3.0 Dart language versions.',
        ),
        isNot(contains('legacy_a')),
        isNot(contains('legacy_b')),
      ),
    );
  });

  test('treats workspace member direct dependencies as direct', () async {
    final server = await servePackages();
    server.serve(
      'old_dep',
      '1.0.0',
      pubspec: {
        'environment': {'sdk': '^2.19.0'},
      },
    );

    await d.dir(appPath, [
      d.pubspec({
        'name': 'workspace_root',
        'environment': {'sdk': '^3.5.0'},
        'workspace': ['pkgs/member'],
      }),
      d.dir('pkgs', [
        d.dir('member', [
          d.pubspec({
            'name': 'member',
            'environment': {'sdk': '^3.5.0'},
            'resolution': 'workspace',
            'dependencies': {'old_dep': '^1.0.0'},
          }),
        ]),
      ]),
    ]).create();

    await pubGet(
      environment: {'_PUB_TEST_SDK_VERSION': '3.5.0'},
      output: contains(
        '1 direct dependency uses a pre-3.0 Dart language version (old_dep).',
      ),
    );
  });

  test('reports pre-3.0 path dependency', () async {
    await d.dir('old_local', [
      d.libPubspec('old_local', '1.0.0', sdk: '^2.19.0'),
    ]).create();
    await d
        .appDir(
          dependencies: {
            'old_local': {'path': '../old_local'},
          },
        )
        .create();

    await pubGet(
      output: contains(
        '1 direct dependency uses a pre-3.0 Dart language version (old_local).',
      ),
    );
  });

  test(
    'does not repeat migration footer when both root and dep are pre-3.0',
    () async {
      final server = await servePackages();
      server.serve(
        'old_dep',
        '1.0.0',
        pubspec: {
          'environment': {'sdk': '^2.19.0'},
        },
      );
      await d
          .appDir(
            dependencies: {'old_dep': '^1.0.0'},
            pubspec: {
              'environment': {'sdk': '^2.19.0'},
            },
          )
          .create();

      await pubGet(
        output: '''
Resolving dependencies...
Downloading packages...
+ old_dep 1.0.0
Changed 1 dependency!
`myapp` has Dart SDK constraint `^2.19.0` (language version 2.19).
1 direct dependency uses a pre-3.0 Dart language version (old_dep).
Dart 4.0 will drop support for pre-3.0 language versions.
Raise `environment.sdk` to at least `3.0.0` (for example, `^3.0.0`).
For details, see https://dart.dev/resources/dart-3-migration
''',
      );
    },
  );

  test('is silent under PUB_SUMMARY_ONLY and on Dart 2.x', () async {
    await d.dir(appPath, [
      d.pubspec({
        'name': 'myapp',
        'environment': {'sdk': '^2.19.0'},
      }),
    ]).create();

    await pubGet(
      environment: {'PUB_SUMMARY_ONLY': '1'},
      output: isNot(contains('pre-3.0')),
    );
    await pubGet(
      environment: {'_PUB_TEST_SDK_VERSION': '2.19.0'},
      output: isNot(contains('pre-3.0')),
    );
  });

  test(
    'global activate warns on pre-3.0 package and ignores dummy root',
    () async {
      final server = await servePackages();
      server
        ..serve(
          'modern_cli',
          '1.0.0',
          pubspec: {
            'environment': {'sdk': '^3.0.0'},
          },
        )
        ..serve(
          'old_cli',
          '1.0.0',
          pubspec: {
            'environment': {'sdk': '^2.19.0'},
          },
        );

      await runPub(
        args: ['global', 'activate', 'modern_cli'],
        output: isNot(contains('pre-3.0')),
      );
      await runPub(
        args: ['global', 'activate', 'old_cli'],
        output: allOf(
          contains(
            '1 direct dependency uses a pre-3.0 Dart language version '
            '(old_cli).',
          ),
          isNot(contains('pub global activate')),
        ),
      );
    },
  );

  test(
    'pub publish suppresses workspace root notice but keeps dependency notice',
    () async {
      final server = await servePackages();
      server.serve(
        'old_dep',
        '1.0.0',
        pubspec: {
          'environment': {'sdk': '^2.19.0'},
        },
      );
      await d
          .validPackage(
            pubspecExtras: {
              'environment': {'sdk': '^2.19.0'},
              'dependencies': {'old_dep': '^1.0.0'},
            },
          )
          .create();

      await runPub(
        args: ['publish', '--dry-run'],
        output: allOf(
          isNot(contains('has Dart SDK constraint')),
          contains(
            '1 direct dependency uses a pre-3.0 Dart language version '
            '(old_dep).',
          ),
        ),
      );
    },
  );
}
