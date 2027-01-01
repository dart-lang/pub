// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:pub/src/http.dart';
import 'package:test/test.dart';

void main() {
  group('tryReadJsonErrorMessage', () {
    for (final contentType in [
      'application/json',
      'application/json; charset="utf-8"',
      'application/vnd.pub.v2+json',
      'APPLICATION/VND.PUB.V2+JSON; charset=utf-8',
    ]) {
      test('accepts content-type $contentType', () async {
        final response = http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'error': {'code': 'RateLimit', 'message': 'Slow down.'},
            }),
          ),
          429,
          headers: {'content-type': contentType},
        );
        expect(await tryReadJsonErrorMessage(response), 'Slow down.');
      });
    }

    test('decodes UTF-8 without a charset parameter', () async {
      // U+2014 is three UTF-8 bytes; decoding as UTF-8 collapses it to a single
      // space instead of three spaces from latin1.
      final response = http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'error': {'message': 'a\u2014b'},
          }),
        ),
        429,
        headers: {'content-type': 'application/json'},
      );
      expect(await tryReadJsonErrorMessage(response), 'a b');
    });

    test('trims whitespace and rejects empty sanitized messages', () async {
      final padded = http.Response(
        jsonEncode({
          'error': {'message': '  \n${'a' * 1024}  '},
        }),
        429,
        headers: {'content-type': 'application/json'},
      );
      expect(await tryReadJsonErrorMessage(padded), 'a' * 1024);

      final controlOnly = http.Response(
        jsonEncode({
          'error': {'message': '\x1b\x00\x7f\n  '},
        }),
        429,
        headers: {'content-type': 'application/json'},
      );
      expect(await tryReadJsonErrorMessage(controlOnly), isNull);
    });

    test(
      'returns null for missing, malformed, or non-JSON content-type',
      () async {
        final body = utf8.encode(
          jsonEncode({
            'error': {'message': 'hidden'},
          }),
        );
        for (final headers in [
          <String, String>{},
          {'content-type': 'text/plain'},
          {'content-type': 'text/html; charset=utf-8'},
          {'content-type': 'application/problem+json'},
          {'content-type': 'not/a/valid/type'},
          {'content-type': 'application/json, text/plain'},
        ]) {
          // Use `Response.bytes` (like `Response.fromStream`) because the
          // `Response` string constructor parses `content-type` itself.
          final response = http.Response.bytes(body, 429, headers: headers);
          expect(await tryReadJsonErrorMessage(response), isNull);
        }
      },
    );

    test('returns null for invalid UTF-8 and unexpected JSON shapes', () async {
      final invalidUtf8 = http.Response.bytes(
        [0xff, 0xfe],
        429,
        headers: {'content-type': 'application/json'},
      );
      expect(await tryReadJsonErrorMessage(invalidUtf8), isNull);

      for (final body in [
        '',
        '{not json',
        '[]',
        'null',
        '{}',
        '{"error": "oops"}',
        '{"error": {}}',
        '{"error": {"message": 123}}',
        '{"error": {"message": null}}',
      ]) {
        final response = http.Response(
          body,
          429,
          headers: {'content-type': 'application/json'},
        );
        expect(await tryReadJsonErrorMessage(response), isNull);
      }
    });

    test('returns null for oversized buffered response', () async {
      final body = utf8.encode(
        jsonEncode({
          'error': {'message': 'a' * (16 * 1024)},
        }),
      );
      final response = http.Response.bytes(
        body,
        429,
        headers: {'content-type': 'application/json'},
      );
      expect(await tryReadJsonErrorMessage(response), isNull);
    });

    test('skips streamed response whose contentLength exceeds limit', () async {
      var listened = false;
      final controller = StreamController<List<int>>(
        onListen: () => listened = true,
      );
      addTearDown(() => controller.close().ignore());
      final response = http.StreamedResponse(
        controller.stream,
        429,
        contentLength: 16 * 1024 + 1,
        headers: {'content-type': 'application/json'},
      );
      expect(await tryReadJsonErrorMessage(response), isNull);
      expect(listened, isFalse);
    });

    test('cancels streamed response that exceeds byte limit', () async {
      final cancelled = Completer<void>();
      final controller = StreamController<List<int>>(
        onCancel: () {
          if (!cancelled.isCompleted) cancelled.complete();
        },
      );
      addTearDown(controller.close);
      final response = http.StreamedResponse(
        controller.stream,
        429,
        headers: {'content-type': 'application/json'},
      );
      final future = tryReadJsonErrorMessage(response);
      controller.add(List<int>.filled(10 * 1024, 0x20));
      controller.add(List<int>.filled(10 * 1024, 0x20));
      expect(await future, isNull);
      await cancelled.future;
    });

    test('returns null when streamed response emits an error', () async {
      final controller = StreamController<List<int>>();
      addTearDown(controller.close);
      final response = http.StreamedResponse(
        controller.stream,
        429,
        headers: {'content-type': 'application/json'},
      );
      final future = tryReadJsonErrorMessage(response);
      controller.add(utf8.encode('{"error":'));
      controller.addError(http.ClientException('connection reset'));
      expect(await future, isNull);
    });

    test('cancels streamed response that exceeds total timeout', () async {
      final cancelled = Completer<void>();
      final controller = StreamController<List<int>>(
        onCancel: () {
          if (!cancelled.isCompleted) cancelled.complete();
        },
      );
      // Trickle bytes faster than the timeout to verify it is a total deadline.
      final trickle = Timer.periodic(const Duration(milliseconds: 10), (_) {
        if (!controller.isClosed) {
          controller.add(const [0x20]);
        }
      });
      addTearDown(() async {
        trickle.cancel();
        await controller.close();
      });
      final response = http.StreamedResponse(
        controller.stream,
        429,
        headers: {'content-type': 'application/json'},
      );
      expect(
        await tryReadJsonErrorMessage(
          response,
          timeout: const Duration(milliseconds: 50),
        ),
        isNull,
      );
      await cancelled.future;
    });
  });
}
