// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

@TestOn('vm')
library;

import 'package:test/test.dart';

import '../descriptor.dart' as d;
import '../test_pub.dart';
import 'utils.dart';

void main() {
  group('should consider a package valid if it', () {
    setUp(() async {
      await servePackages();
      await d.validPackage().create();
    });

    test('imports only non-deprecated dart:* libraries', () async {
      await d.dir(appPath, [
        d.dir('lib', [
          d.file('test_pkg.dart', '''
import 'dart:async';
import 'dart:convert';
import 'dart:io';

Future<String> encode(Object value) async => jsonEncode(value);
bool get isLinux => Platform.isLinux;
'''),
        ]),
      ]).create();

      await expectValidation();
    });

    test(
      'imports deprecated dart:* libraries only in test/ or example/',
      () async {
        await d.dir(appPath, [
          d.dir('lib', [d.file('test_pkg.dart', 'int value = 1;')]),
          d.dir('test', [
            d.file('mirrors_test.dart', '''
import 'dart:mirrors';
void main() {
  currentMirrorSystem();
}
'''),
          ]),
          d.dir('example', [
            d.file('main.dart', '''
import 'dart:html';
void main() {
  window;
}
'''),
          ]),
        ]).create();

        await expectValidation();
      },
    );
  });

  group('should warn if a package', () {
    setUp(() async {
      await servePackages();
      await d.validPackage().create();
    });

    test(
      'imports dart:mirrors in lib/ even when ignored by analyzer',
      () async {
        await d.dir(appPath, [
          d.dir('lib', [
            d.file('test_pkg.dart', '''
// ignore: deprecated_member_use
import 'dart:mirrors';

Object system() => currentMirrorSystem();
'''),
          ]),
        ]).create();

        await expectValidationWarning(
          'This package imports or exports a deprecated `dart:*` library '
          'scheduled for removal in Dart 4.0:\n'
          '  - `dart:mirrors` (lib/test_pkg.dart)\n'
          '  See https://dart.dev/resources/dart-4-migration for migration '
          'guidance.',
        );
      },
    );

    test('exports a deprecated dart:* library', () async {
      await d.dir(appPath, [
        d.dir('lib', [
          d.file('test_pkg.dart', '''
// ignore: deprecated_member_use
export 'dart:cli';
'''),
        ]),
      ]).create();

      await expectValidationWarning('- `dart:cli` (lib/test_pkg.dart)');
    });

    test(
      'imports deprecated dart:* libraries in bin/ and hook/build.dart',
      () async {
        await d.dir(appPath, [
          d.dir('lib', [d.file('test_pkg.dart', 'int value = 1;')]),
          d.dir('bin', [
            d.file('tool.dart', '''
// ignore: deprecated_member_use
import 'dart:mirrors';

void main() {
  currentMirrorSystem();
}
'''),
          ]),
          d.dir('hook', [
            d.file('build.dart', '''
// ignore: deprecated_member_use
export 'dart:cli';

void main() {}
'''),
          ]),
        ]).create();

        await expectValidationWarning(
          'This package imports or exports deprecated `dart:*` libraries '
          'scheduled for removal in Dart 4.0:\n'
          '  - `dart:cli` (hook/build.dart)\n'
          '  - `dart:mirrors` (bin/tool.dart)',
        );
      },
    );

    test(
      'references a deprecated dart:* library in a conditional import URI',
      () async {
        await d.dir(appPath, [
          d.dir('lib', [
            d.file('test_pkg.dart', '''
// ignore: deprecated_member_use
import 'dart:async' if (dart.library.mirrors) 'dart:mirrors';

Future<void> run() async {}
'''),
          ]),
        ]).create();

        await expectValidationWarning('- `dart:mirrors` (lib/test_pkg.dart)');
      },
    );

    test('truncates the file list when more than 5 files match', () async {
      await d.dir(appPath, [
        d.dir('lib', [
          for (var i = 1; i <= 7; i++)
            d.file('f$i.dart', '''
// ignore: deprecated_member_use
import 'dart:mirrors';

Object s$i() => currentMirrorSystem();
'''),
        ]),
      ]).create();

      await expectValidationWarning(
        '- `dart:mirrors` (lib/f1.dart, lib/f2.dart, lib/f3.dart, '
        'lib/f4.dart, lib/f5.dart, and 2 more)',
      );
    });
  });
}
