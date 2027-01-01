// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

@TestOn('vm || browser')
library;

import 'dart:convert';

import 'package:pub/src/gzip/gzip.dart';
import 'package:tar/tar.dart';
import 'package:test/test.dart';

/// A `.tar.gz` with one file `x.txt` containing 256 KiB of `x`.
///
/// It decompresses to 266240 bytes, more than one output chunk of the
/// browser's `DecompressionStream`. The gzip trailer ends with a zero byte.
final List<int> _archive = base64.decode(
  'H4sIAAAAAAAC/+3NwQmAMBAEwJRiBRIhxHpsQSOkfIP4iX/9ZOazx7JwdS61hG/FJqd0Z9Pl'
  '0nfPndc2n2L4wXmUbW8vw5gqAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
  'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
  'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
  'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
  'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
  'AMBLAAAAYAgXperEWgAQBAA=',
);

/// [_archive] with trailing zero bytes after the gzip stream, like some
/// archives on pub.dev (for example `nested-1.0.0` and `uri-1.0.0`).
final List<int> _paddedArchive = [..._archive, ...List.filled(1024, 0)];

Future<List<int>> _decode(List<int> gzipped) =>
    Stream.value(gzipped).transform(gzipDecoder).expand((c) => c).toList();

/// Decodes [gzipped] and returns the bytes received before any error.
///
/// `dart:io` reports an error for the trailing padding after all data, so only
/// the data is compared.
Future<List<int>> _decodeIgnoringErrors(List<int> gzipped) async {
  final decoded = <int>[];
  try {
    await for (final chunk in Stream.value(gzipped).transform(gzipDecoder)) {
      decoded.addAll(chunk);
    }
  } on Object {
    // Ignore, see above.
  }
  return decoded;
}

void main() {
  test('gzipDecoder can decode a gzipped string', () async {
    // "Hello, world!" gzipped
    final List<int> gzipped = base64.decode(
      'H4sIAAAAAAAAA/NIzcnJ11Eozy/KSVEEAObG5usNAAAA',
    );
    final decoded = await Stream.value(gzipped).transform(gzipDecoder).toList();
    expect(utf8.decode(decoded.expand((e) => e).toList()), 'Hello, world!');
  });

  test('gzipDecoder decodes all data before trailing padding', () async {
    expect(await _decodeIgnoringErrors(_paddedArchive), hasLength(266240));
  });

  test('tar.gz with trailing padding can be extracted', () async {
    final reader = TarReader(
      Stream.value(_paddedArchive).transform(gzipDecoder),
    );
    expect(await reader.moveNext(), isTrue);
    expect(reader.current.name, 'x.txt');
    final contents = await reader.current.contents.expand((c) => c).toList();
    expect(contents, hasLength(256 * 1024));
    expect(contents.every((b) => b == 0x78), isTrue);
    expect(await reader.moveNext(), isFalse);
  });

  test('gzipDecoder reports corrupt data', () async {
    // Change a byte in the middle of the compressed data.
    final corrupt = [..._paddedArchive];
    corrupt[_archive.length ~/ 2] ^= 0xff;
    await expectLater(_decode(corrupt), throwsA(anything));
  });
}
