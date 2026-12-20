// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

@TestOn('vm')
library;

import 'package:pub/src/path.dart';
import 'package:test/test.dart';

import '../descriptor.dart' as d;
import '../test_pub.dart';
import 'utils.dart';

d.DirectoryDescriptor workspacePackage(
  List<String> workspace,
  List<d.Descriptor> contents, {
  String sdk = '^3.5.0',
}) => d.dir(appPath, [
  ...d.validPackage().contents.where(
    (descriptor) => descriptor.name != 'pubspec.yaml',
  ),
  d.libPubspec('test_pkg', '1.0.0', sdk: sdk, extras: {'workspace': workspace}),
  ...contents,
]);

d.DirectoryDescriptor member(String name, {String sdk = '^3.5.0'}) => d.dir(
  name,
  [d.libPubspec(name, '1.0.0', sdk: sdk, resolutionWorkspace: true)],
);

void main() {
  test('accepts published workspace packages', () async {
    await workspacePackage(['sub_pkg'], [member('sub_pkg')]).create();

    await expectValidation(environment: {'_PUB_TEST_SDK_VERSION': '3.5.0'});
  });

  test('rejects a workspace package excluded by .pubignore', () async {
    await workspacePackage(
      ['sub_pkg'],
      [d.file('.pubignore', 'sub_pkg/'), member('sub_pkg')],
    ).create();

    await expectValidationError(
      'The `workspace` entry `sub_pkg` in pubspec.yaml '
      'does not match any package in the published archive.',
      environment: {'_PUB_TEST_SDK_VERSION': '3.5.0'},
    );
  });

  test('rejects a workspace package excluded by its own .pubignore', () async {
    await workspacePackage(
      ['sub_pkg'],
      [
        d.dir('sub_pkg', [d.file('.pubignore', '*')]),
        member('sub_pkg'),
      ],
    ).create();

    await expectValidationError(
      'The `workspace` entry `sub_pkg` in pubspec.yaml '
      'does not match any package in the published archive.',
      environment: {'_PUB_TEST_SDK_VERSION': '3.5.0'},
    );
  });

  // The glob is in a nested workspace package, because `dart analyze` only
  // looks at the root pubspec.yaml, and older analyzers report workspace globs
  // as missing paths.
  d.DirectoryDescriptor nestedGlobWorkspace(String pubignore) =>
      workspacePackage(
        ['sub'],
        [
          d.file('.pubignore', pubignore),
          d.dir('sub', [
            d.libPubspec(
              'sub',
              '1.0.0',
              sdk: '^3.11.0',
              resolutionWorkspace: true,
              extras: {
                'workspace': ['pkgs/*'],
              },
            ),
            d.dir('pkgs', [
              member('a', sdk: '^3.11.0'),
              member('b', sdk: '^3.11.0'),
            ]),
          ]),
        ],
        sdk: '^3.11.0',
      );

  test('accepts a glob that still matches a published package', () async {
    await nestedGlobWorkspace('sub/pkgs/b/').create();

    await expectValidation(environment: {'_PUB_TEST_SDK_VERSION': '3.11.0'});
  });

  test('rejects a glob that matches no published package', () async {
    await nestedGlobWorkspace('sub/pkgs/').create();

    await expectValidationError(
      'The `workspace` entry `pkgs/*` in ${p.join('sub', 'pubspec.yaml')} '
      'does not match any package in the published archive.',
      environment: {'_PUB_TEST_SDK_VERSION': '3.11.0'},
    );
  });
}
