// Copyright (c) 2025, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

@TestOn('vm')
library;

import 'package:pub/src/path.dart';
import 'package:test/test.dart';

import '../../descriptor.dart';
import '../../test_pub.dart';

const _deprecationWarning = '''
Warning: `dart pub global activate` is deprecated and will be removed in Dart 4.0.
Use `dart install <package>` instead.
Learn more: https://dart.dev/go/pub-global-migration''';

void main() {
  test('activating a package from path warns if package uses hooks', () async {
    final server = await servePackages();
    server.serve(
      'uses_hooks',
      '1.0.0',
      contents: [
        dir('hook', [file('build.dart')]),
      ],
    );
    server.serve(
      'uses_link_hook',
      '1.0.0',
      contents: [
        dir('hook', [file('link.dart')]),
      ],
    );
    server.serve('uses_no_hooks', '1.0.0');

    await dir(appPath, [
      libPubspec(
        'foo',
        '1.2.3',
        extras: {
          'workspace': [
            'pkgs/foo_hooks',
            'pkgs/foo_link_hook',
            'pkgs/foo_dev_hooks',
            'pkgs/foo_no_hooks',
          ],
        },
        sdk: '^3.5.0',
      ),
      dir('pkgs', [
        dir('foo_hooks', [
          libPubspec(
            'foo_hooks',
            '1.1.1',
            deps: {'uses_hooks': '^1.0.0'},
            resolutionWorkspace: true,
          ),
        ]),
        dir('foo_link_hook', [
          libPubspec(
            'foo_link_hook',
            '1.1.1',
            deps: {'uses_link_hook': '^1.0.0'},
            resolutionWorkspace: true,
          ),
        ]),
        dir('foo_dev_hooks', [
          libPubspec(
            'foo_dev_hooks',
            '1.1.1',
            devDeps: {'uses_hooks': '^1.0.0'},
            resolutionWorkspace: true,
          ),
        ]),
        dir('foo_no_hooks', [
          libPubspec(
            'foo_no_hooks',
            '1.1.1',
            deps: {'uses_no_hooks': '^1.0.0'},
            resolutionWorkspace: true,
          ),
        ]),
      ]),
    ]).create();

    await runPub(
      args: ['global', 'activate', '-spath', p.join('pkgs', 'foo_hooks')],
      environment: {'_PUB_TEST_SDK_VERSION': '3.5.0'},
      error: '''
$_deprecationWarning
Warning: The dependency of foo_hooks, uses_hooks uses hooks.
`dart pub global activate` does not run hooks, so executables relying on them may fail at runtime.''',
    );

    await runPub(
      args: ['global', 'activate', '-spath', p.join('pkgs', 'foo_link_hook')],
      environment: {'_PUB_TEST_SDK_VERSION': '3.5.0'},
      error: '''
$_deprecationWarning
Warning: The dependency of foo_link_hook, uses_link_hook uses hooks.
`dart pub global activate` does not run hooks, so executables relying on them may fail at runtime.''',
    );

    await runPub(
      args: ['global', 'activate', '-spath', p.join('pkgs', 'foo_dev_hooks')],
      environment: {'_PUB_TEST_SDK_VERSION': '3.5.0'},
      error: _deprecationWarning,
    );

    await runPub(
      args: ['global', 'activate', '-spath', p.join('pkgs', 'foo_no_hooks')],
      environment: {'_PUB_TEST_SDK_VERSION': '3.5.0'},
      error: _deprecationWarning,
    );
  });

  test('activating a hosted package warns if package or its dependencies use'
      ' hooks', () async {
    final server = await servePackages();
    server.serve(
      'uses_hooks',
      '1.0.0',
      contents: [
        dir('hook', [file('build.dart')]),
      ],
    );
    server.serve(
      'uses_link_hook',
      '1.0.0',
      contents: [
        dir('hook', [file('link.dart')]),
      ],
    );
    server.serve('foo_hooks', '1.1.1', deps: {'uses_hooks': '^1.0.0'});
    server.serve(
      'foo_multiple_hooks',
      '1.0.0',
      deps: {'uses_hooks': '^1.0.0', 'uses_link_hook': '^1.0.0'},
    );
    server.serve(
      'foo_hooks_in_dev_deps',
      '1.0.0',
      pubspec: {
        'dev_dependencies': {'uses_hooks': '^1.0.0'},
      },
    );

    await runPub(
      args: ['global', 'activate', 'uses_hooks'],
      environment: {'_PUB_TEST_SDK_VERSION': '3.5.0'},
      error: '''
$_deprecationWarning
Warning: Package uses_hooks uses hooks.
`dart pub global activate` does not run hooks, so executables relying on them may fail at runtime.''',
    );

    await runPub(
      args: ['global', 'activate', 'uses_link_hook'],
      environment: {'_PUB_TEST_SDK_VERSION': '3.5.0'},
      error: '''
$_deprecationWarning
Warning: Package uses_link_hook uses hooks.
`dart pub global activate` does not run hooks, so executables relying on them may fail at runtime.''',
    );

    await runPub(
      args: ['global', 'activate', 'foo_hooks'],
      environment: {'_PUB_TEST_SDK_VERSION': '3.5.0'},
      error: '''
$_deprecationWarning
Warning: The dependency of foo_hooks, uses_hooks uses hooks.
`dart pub global activate` does not run hooks, so executables relying on them may fail at runtime.''',
    );

    await runPub(
      args: ['global', 'activate', 'foo_multiple_hooks'],
      environment: {'_PUB_TEST_SDK_VERSION': '3.5.0'},
      error: '''
$_deprecationWarning
Warning: Packages using hooks: uses_hooks, uses_link_hook.
`dart pub global activate` does not run hooks, so executables relying on them may fail at runtime.''',
    );

    await runPub(
      args: ['global', 'activate', 'foo_hooks_in_dev_deps'],
      environment: {'_PUB_TEST_SDK_VERSION': '3.5.0'},
      error: _deprecationWarning,
    );
  });

  test('cache repair includes the migration hint when reactivating packages'
      ' that use hooks', () async {
    final server = await servePackages();
    server.serve(
      'uses_hooks',
      '1.0.0',
      contents: [
        dir('hook', [file('build.dart')]),
      ],
    );

    await dir(appPath, [
      libPubspec(
        'path_hooks',
        '1.0.0',
        deps: {'uses_hooks': '^1.0.0'},
        sdk: '^3.5.0',
      ),
    ]).create();

    await runPub(
      args: ['global', 'activate', 'uses_hooks'],
      environment: {'_PUB_TEST_SDK_VERSION': '3.5.0'},
    );
    await runPub(
      args: ['global', 'activate', '-spath', '.'],
      environment: {'_PUB_TEST_SDK_VERSION': '3.5.0'},
    );

    await runPub(
      args: ['cache', 'repair', '--all'],
      environment: {'_PUB_TEST_SDK_VERSION': '3.5.0'},
      error: allOf(
        contains('''
Warning: Package uses_hooks uses hooks.
`dart pub global activate` does not run hooks, so executables relying on them may fail at runtime.
Use `dart install` instead.
Learn more: https://dart.dev/go/pub-global-migration'''),
        contains('''
Warning: The dependency of path_hooks, uses_hooks uses hooks.
`dart pub global activate` does not run hooks, so executables relying on them may fail at runtime.
Use `dart install` instead.
Learn more: https://dart.dev/go/pub-global-migration'''),
        isNot(contains('is deprecated')),
      ),
    );
  });
}
