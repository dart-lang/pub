// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

@TestOn('vm')
library;

import 'package:pub/src/package_name.dart';
import 'package:pub/src/solver/incompatibility.dart';
import 'package:pub/src/solver/incompatibility_cause.dart';
import 'package:pub/src/solver/term.dart';
import 'package:pub/src/source/hosted.dart';
import 'package:pub_semver/pub_semver.dart';
import 'package:test/test.dart';

void main() {
  test('andToString fallback formats both line numbers in parentheses', () {
    final a = PackageRef('a', HostedDescription('a', 'https://pub.dev'));
    final b = PackageRef('b', HostedDescription('b', 'https://pub.dev'));
    final first = Incompatibility([
      Term(a.withConstraint(Version.parse('1.0.0')), true),
    ], NoVersionsIncompatibilityCause());
    final second = Incompatibility([
      Term(b.withConstraint(Version.parse('2.0.0')), true),
    ], NoVersionsIncompatibilityCause());

    expect(
      first.andToString(second, thisLine: 1, otherLine: 2),
      'no versions of a match 1.0.0 (1) and no versions of b match 2.0.0 (2)',
    );
    expect(
      first.andToString(second, otherLine: 2, formatName: (n) => '<$n>'),
      'no versions of <a> match 1.0.0 and no versions of <b> match 2.0.0 (2)',
    );
  });
}
