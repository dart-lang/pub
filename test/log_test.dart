// Copyright (c) 2022, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'package:pub/src/log.dart';
import 'package:pub/src/utils.dart';
import 'package:test/test.dart';

void main() {
  test('limitLength', () {
    expect(limitLength('', 7), '');
    expect(limitLength('x', 7), 'x');
    expect(limitLength('x' * 7, 7), 'x' * 7);
    expect(limitLength('x' * 8, 7), 'x[...]x');
    expect(limitLength('x' * 1000, 7), 'x[...]x');
    expect(limitLength('', 8), '');
    expect(limitLength('x', 8), 'x');
    expect(limitLength('x' * 8, 8), 'x' * 8);
    expect(limitLength('x' * 9, 8), 'xx[...]x');
    expect(limitLength('x' * 1000, 8), 'xx[...]x');
  });

  group('ANSI formatting', () {
    tearDown(() {
      forceColors = ForceColorOption.auto;
    });

    test('preserves outer bold across nested colors and bold', () {
      forceColors = ForceColorOption.always;

      expect(
        bold('${cyan('foo')} is forbidden'),
        '\u001b[1m\u001b[36mfoo\u001b[39m is forbidden\u001b[0m',
      );
      expect(
        bold('a ${bold('b')} c'),
        '\u001b[1ma \u001b[1mb\u001b[0m\u001b[1m c\u001b[0m',
      );
      expect(
        bold('a ${gray('b')} c'),
        '\u001b[1ma \u001b[38;5;245mb\u001b[0m\u001b[1m c\u001b[0m',
      );
    });

    test('preserves outer color and bold when nesting colors', () {
      forceColors = ForceColorOption.always;

      expect(
        red('a ${cyan('b')} c'),
        '\u001b[31ma \u001b[36mb\u001b[31m c\u001b[39m',
      );
      expect(
        red('a ${bold('b')} c'),
        '\u001b[31ma \u001b[1mb\u001b[0m\u001b[31m c\u001b[39m',
      );
      expect(
        red(bold('a ${cyan('b')} c')),
        '\u001b[31m\u001b[1ma '
        '\u001b[36mb\u001b[31m c\u001b[0m\u001b[31m\u001b[39m',
      );
    });

    test('responds dynamically to forceColors changes', () {
      forceColors = ForceColorOption.never;
      expect(bold(cyan('foo')), 'foo');
      expect(link('foo', 'https://pub.dev/packages/foo'), 'foo');

      forceColors = ForceColorOption.always;
      expect(bold(cyan('foo')), '\u001b[1m\u001b[36mfoo\u001b[39m\u001b[0m');
      expect(
        link('foo', 'https://pub.dev/packages/foo'),
        '\u001b]8;;https://pub.dev/packages/foo\u001b\\foo\u001b]8;;\u001b\\',
      );

      forceColors = ForceColorOption.never;
      expect(bold(cyan('foo')), 'foo');
    });
  });
}
