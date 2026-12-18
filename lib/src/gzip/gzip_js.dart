// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:math';
import 'dart:typed_data';

import 'package:async/async.dart';
import 'package:web/web.dart' as web;

/// Web implementation of gzipDecoder using the browser's `DecompressionStream`.
Converter<List<int>, List<int>> get gzipDecoder => const BrowserGZipDecoder();

const bool _isDart2Wasm = bool.fromEnvironment('dart.tool.dart2wasm');

/// A [Converter] that decompresses gzip-compressed data using the browser's
/// `DecompressionStream` API.
class BrowserGZipDecoder extends Converter<List<int>, List<int>> {
  const BrowserGZipDecoder();

  @override
  List<int> convert(List<int> input) {
    // The browser's DecompressionStream API is asynchronous, so we cannot
    // implement this synchronously.
    throw UnsupportedError(
      'Synchronous gzip decoding is not supported on the web.',
    );
  }

  @override
  Stream<List<int>> bind(Stream<List<int>> stream) {
    final controller = StreamController<List<int>>();
    unawaited(_pipe(stream, controller));
    return controller.stream;
  }

  bool _isHarmlessPaddingError(Object e) {
    // Some .tar.gz may contain harmless padding, which DecrompressionStream in
    // the browsers are sensitive to. Example:
    // https://pub.dev/api/archives/lints-1.0.1.tar.gz
    final errorMessage = e.toString().toLowerCase();
    // Match the specific EOF padding errors from V8, SpiderMonkey, and WebKit
    return errorMessage.contains('junk found') ||
        errorMessage.contains('unexpected input') ||
        errorMessage.contains('extra bytes');
  }

  Future<void> _pipe(
    Stream<List<int>> stream,
    StreamController<List<int>> controller,
  ) async {
    // Collect the whole input, so it can be decoded again below.
    final Uint8List bytes;
    try {
      bytes = await collectBytes(stream);
    } catch (e, st) {
      controller.addError(e, st);
      await controller.close();
      return;
    }
    var (:emitted, :error, :stackTrace) = await _decode(
      bytes,
      controller,
      skip: 0,
    );
    if (error != null && _isHarmlessPaddingError(error)) {
      // The browser can discard output that is not read yet when it errors
      // the stream for the padding and we get data loss.
      // So we try to decode again without it,
      // and add only the output that was not added yet.
      for (final end in _gzipEndCandidates(bytes)) {
        // ISIZE is the size of the uncompressed data and the last part of the
        // gzip data. It cannot be smaller than the output we already have.
        final isize = ByteData.sublistView(
          bytes,
          end - 4,
          end,
        ).getUint32(0, Endian.little);
        if (isize < emitted) continue;
        final retry = await _decode(
          Uint8List.sublistView(bytes, 0, end),
          controller,
          skip: emitted,
        );
        emitted = retry.emitted;
        if (retry.error == null) {
          error = null;
          break;
        }
      }
    }
    if (error != null) {
      controller.addError(error, stackTrace);
    }
    await controller.close();
  }

  /// Returns the possible ends of the gzip stream in [bytes], if [bytes] has
  /// zero padding after the gzip stream.
  ///
  /// The gzip stream ends with a 4 byte ISIZE. ISIZE is not 0 unless the data
  /// is empty (or a multiple of 4 GiB), so at most 3 of its bytes are zero.
  /// The gzip stream therefore ends at most 3 bytes after the last non-zero
  /// byte.
  Iterable<int> _gzipEndCandidates(Uint8List bytes) sync* {
    // A gzip stream has at least a 10 byte header and an 8 byte trailer.
    const minLength = 18;
    final lastNonZero = bytes.lastIndexWhere((b) => b != 0);
    for (var end = lastNonZero + 1; end <= lastNonZero + 4; end++) {
      // Without padding, the input is the same as before.
      if (end >= bytes.length) break;
      if (end >= minLength) yield end;
    }
  }

  /// Decodes [input] and adds the output after the first [skip] bytes to
  /// [controller].
  ///
  /// Returns the number of output bytes that [controller] has after this call,
  /// and the error that stopped decoding, if any. The caller decides if the
  /// error is harmless.
  Future<({int emitted, Object? error, StackTrace? stackTrace})> _decode(
    Uint8List input,
    StreamController<List<int>> controller, {
    required int skip,
  }) async {
    final decompressionStream = web.DecompressionStream('gzip');
    final writer = decompressionStream.writable.getWriter();
    final reader =
        decompressionStream.readable.getReader()
            as web.ReadableStreamDefaultReader;
    var decoded = 0;
    Object? error;
    StackTrace? stackTrace;

    final readFuture = () async {
      try {
        while (true) {
          final result = await reader.read().toDart;
          if (result.done) break;
          var value = (result.value as JSUint8Array).toDart;
          // Skip output that [controller] already has from an earlier decode.
          final start = decoded;
          decoded += value.length;
          if (decoded <= skip) continue;
          if (start < skip) {
            value = Uint8List.sublistView(value, skip - start);
          }
          // On dart2wasm, `JSUint8Array.toDart` returns a JS-backed
          // `JSUint8ArrayImpl` where every element read crosses FFI. Copy it
          // into a WasmGC `Uint8List` once before `package:tar` processes it.
          controller.add(_isDart2Wasm ? Uint8List.fromList(value) : value);
        }
      } catch (e, st) {
        error ??= e;
        stackTrace ??= st;
      } finally {
        reader.releaseLock();
      }
    }();

    try {
      await writer.write(input.toJS).toDart;
      await writer.close().toDart;
    } catch (e, st) {
      error ??= e;
      stackTrace ??= st;
    }
    await readFuture;
    return (emitted: max(decoded, skip), error: error, stackTrace: stackTrace);
  }
}
