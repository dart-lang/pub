// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

@TestOn('vm')
library;

import 'package:pub/src/lock_file.dart';
import 'package:pub/src/path.dart';
import 'package:pub/src/system_cache.dart';
import 'package:test/test.dart';

import '../../descriptor.dart' as d;
import '../../test_pub.dart';

void main() {
  String lockedVersion(String package) {
    final lockfilePath = p.join(d.sandbox, appPath, 'pubspec.lock');
    final lockfile = LockFile.load(lockfilePath, SystemCache().sources);
    return lockfile.packages[package]!.version.toString();
  }

  test('unlocks a path dependency when its version changes offline', () async {
    await d.dir('foo', [
      d.libDir('foo'),
      d.libPubspec('foo', '1.0.0'),
    ]).create();

    await d.dir(appPath, [
      d.appPubspec(
        dependencies: {
          'foo': {'path': '../foo'},
        },
      ),
    ]).create();

    await pubGet(args: ['--offline']);
    expect(lockedVersion('foo'), '1.0.0');

    for (final version in ['1.0.1', '1.1.0-dev', '1.1.0']) {
      await d.dir('foo', [d.libPubspec('foo', version)]).create();
      await pubGet(args: ['--offline']);
      expect(lockedVersion('foo'), version);
    }
  });

  test(
    'downgrade unlocks a path dependency when its version changes offline',
    () async {
      await d.dir('foo', [
        d.libDir('foo'),
        d.libPubspec('foo', '1.0.0'),
      ]).create();

      await d.dir(appPath, [
        d.appPubspec(
          dependencies: {
            'foo': {'path': '../foo'},
          },
        ),
      ]).create();

      await pubGet(args: ['--offline']);
      expect(lockedVersion('foo'), '1.0.0');

      await d.dir('foo', [d.libPubspec('foo', '1.0.1')]).create();
      await pubDowngrade(
        args: ['--offline'],
        warning:
            'Warning: Downgrading when offline may not update you to '
            'the oldest versions of your dependencies.',
      );
      expect(lockedVersion('foo'), '1.0.1');
    },
  );
}
