// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

@TestOn('vm')
library;

import 'package:pub/src/io.dart' show EnvironmentKeys;
import 'package:test/test.dart';

import '../descriptor.dart' as d;
import '../test_pub.dart';

void main() {
  test('global activate warns on stderr and recommends dart install', () async {
    final server = await servePackages();
    server.serve(
      'foo',
      '1.0.0',
      contents: [
        d.dir('bin', [d.file('foo.dart', "main() => print('ok');")]),
      ],
    );

    await runPub(
      args: ['global', 'activate', '--no-executables', 'foo'],
      output: allOf(
        contains('Activated foo 1.0.0.'),
        isNot(contains('deprecated')),
      ),
      error: '''
Warning: `dart pub global activate` is deprecated and will be removed in Dart 4.0.
Use `dart install <package>` instead.
See https://dart.dev/tools/dart-install for details.''',
    );
  });

  test('global list warns on stderr without polluting stdout', () async {
    final server = await servePackages();
    server.serve('foo', '1.0.0');

    await runPub(args: ['global', 'activate', 'foo']);

    await runPub(
      args: ['global', 'list'],
      output: 'foo 1.0.0',
      error: '''
Warning: `dart pub global list` is deprecated and will be removed in Dart 4.0.
Use `dart installed` instead.
See https://dart.dev/tools/dart-install for details.''',
    );
  });

  test('global run warns on stderr without polluting stdout', () async {
    final server = await servePackages();
    server.serve(
      'foo',
      '1.0.0',
      contents: [
        d.dir('bin', [d.file('foo.dart', "main() => print('ok');")]),
      ],
    );

    await runPub(args: ['global', 'activate', 'foo']);

    await runPub(
      args: ['global', 'run', 'foo'],
      output: 'ok',
      error: '''
Warning: `dart pub global run` is deprecated and will be removed in Dart 4.0.
Use `dart run <package>[:<executable>]@` or install with `dart install <package>` instead.
See https://dart.dev/tools/dart-install for details.''',
    );
  });

  test('global deactivate does not emit a deprecation warning', () async {
    final server = await servePackages();
    server.serve('foo', '1.0.0');

    await runPub(args: ['global', 'activate', 'foo']);

    await runPub(
      args: ['global', 'deactivate', 'foo'],
      output: 'Deactivated package foo 1.0.0.',
      error: isEmpty,
    );
  });

  test(
    'flutter pub global recommends dart commands, not flutter install',
    () async {
      final server = await servePackages();
      server.serve(
        'foo',
        '1.0.0',
        contents: [
          d.dir('bin', [d.file('foo.dart', "main() => print('ok');")]),
        ],
      );

      final flutterEnv = {'PUB_ENVIRONMENT': 'flutter_cli'};

      await runPub(
        args: ['global', 'activate', 'foo'],
        environment: flutterEnv,
        error: allOf(
          contains('`flutter pub global activate` is deprecated'),
          contains('Use `dart install <package>` instead.'),
          isNot(contains('flutter install')),
        ),
      );

      await runPub(
        args: ['global', 'list'],
        environment: flutterEnv,
        output: 'foo 1.0.0',
        error: allOf(
          contains('`flutter pub global list` is deprecated'),
          contains('Use `dart installed` instead.'),
          isNot(contains('flutter installed')),
        ),
      );

      await runPub(
        args: ['global', 'run', 'foo'],
        environment: flutterEnv,
        output: 'ok',
        error: allOf(
          contains('`flutter pub global run` is deprecated'),
          contains('Use `dart run <package>[:<executable>]@`'),
          contains('`dart install <package>`'),
          isNot(contains('flutter run')),
          isNot(contains('flutter install')),
        ),
      );
    },
  );

  test(
    'deprecation warning is still emitted on stderr when not a terminal',
    () async {
      final server = await servePackages();
      server.serve('foo', '1.0.0');

      await runPub(args: ['global', 'activate', 'foo']);

      await runPub(
        args: ['global', 'list'],
        environment: {EnvironmentKeys.forceTerminalOutput: '0'},
        output: 'foo 1.0.0',
        error: contains('`dart pub global list` is deprecated'),
      );
    },
  );

  test('--verbosity=error suppresses the deprecation warning', () async {
    final server = await servePackages();
    server.serve('foo', '1.0.0');

    await runPub(args: ['global', 'activate', 'foo']);

    await runPub(
      args: ['--verbosity=error', 'global', 'list'],
      output: isEmpty,
      error: isEmpty,
    );
  });

  test(
    'pub --help marks global deprecated and describes alternatives',
    () async {
      await runPub(
        args: ['--help'],
        output: allOf(
          contains('(Deprecated) Work with global packages.'),
          contains('dart install'),
          contains('dart run <package>@'),
        ),
        error: isEmpty,
      );

      await runPub(
        args: ['global', '--help'],
        output: allOf(
          contains('Work with global packages.'),
          contains('Deprecated: `dart pub global` is deprecated'),
          contains('Dart 4.0'),
          contains('dart install'),
        ),
        error: isEmpty,
      );
    },
  );

  test('cache repair does not emit a global deprecation warning', () async {
    final server = await servePackages();
    server.serve(
      'foo',
      '1.0.0',
      contents: [
        d.dir('bin', [d.file('foo.dart', "main() => print('ok');")]),
      ],
    );

    await runPub(args: ['global', 'activate', 'foo']);

    await runPub(
      args: ['cache', 'repair', '--all'],
      output: contains('Reactivated 1 package.'),
      error: isEmpty,
    );
  });
}
