// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:http2/http2.dart';
import 'package:pub/src/bench_metrics.dart';
import 'package:pub/src/command_runner.dart';
import 'package:pub/src/http.dart';
import 'package:pub/src/io.dart';

// ---------------------------------------------------------------------------
// 1. dart:io HTTP/1.1 baseline client with lightweight telemetry
// ---------------------------------------------------------------------------
final class DartIoBenchClient extends http.BaseClient {
  final IOClient _inner;

  DartIoBenchClient() : _inner = IOClient(HttpClient());

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final resp = await _inner.send(request);
    var bytes = 0;
    final countingStream = resp.stream.transform(
      StreamTransformer<List<int>, List<int>>.fromHandlers(
        handleData: (data, sink) {
          bytes += data.length;
          sink.add(data);
        },
        handleDone: (sink) {
          BenchMetrics.recordResponse(
            statusCode: resp.statusCode,
            protocol: 'h1.1',
            bodyByteCount: bytes,
          );
          sink.close();
        },
      ),
    );
    return http.StreamedResponse(
      countingStream,
      resp.statusCode,
      contentLength: resp.contentLength,
      request: resp.request,
      headers: resp.headers,
      isRedirect: resp.isRedirect,
      persistentConnection: resp.persistentConnection,
      reasonPhrase: resp.reasonPhrase,
    );
  }

  @override
  void close() {
    _inner.close();
  }
}

// ---------------------------------------------------------------------------
// 2. package:http2 client (supports both default and tuned ClientSettings)
// ---------------------------------------------------------------------------
final class Http2BenchClient extends http.BaseClient {
  final ClientSettings? settings;
  final bool tcpNoDelay;
  final IOClient _fallbackClient = IOClient(HttpClient());
  final Map<(String, int), Future<ClientTransportConnection>> _connections = {};

  static const _forbiddenHeaders = {
    'host',
    'connection',
    'keep-alive',
    'proxy-connection',
    'transfer-encoding',
    'upgrade',
  };

  Http2BenchClient({this.settings, this.tcpNoDelay = false});

  Future<ClientTransportConnection> _getConnection(Uri uri) async {
    final port = uri.hasPort ? uri.port : 443;
    final key = (uri.host, port);
    while (true) {
      final existing = _connections[key];
      if (existing != null) {
        try {
          final conn = await existing;
          if (conn.isOpen) return conn;
        } catch (_) {
          // Fall through to reconnect.
        }
        if (identical(_connections[key], existing)) {
          unawaited(_connections.remove(key));
        } else {
          continue;
        }
      }

      final future = () async {
        final socket = await SecureSocket.connect(
          uri.host,
          port,
          supportedProtocols: const ['h2'],
        );
        if (socket.selectedProtocol != 'h2') {
          await socket.close();
          throw http.ClientException(
            'ALPN did not negotiate h2 (got ${socket.selectedProtocol})',
            uri,
          );
        }
        if (tcpNoDelay) {
          socket.setOption(SocketOption.tcpNoDelay, true);
        }
        BenchMetrics.connects++;
        return ClientTransportConnection.viaSocket(socket, settings: settings);
      }();
      _connections[key] = future;
      try {
        return await future;
      } catch (_) {
        if (identical(_connections[key], future)) {
          unawaited(_connections.remove(key));
        }
        rethrow;
      }
    }
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.scheme != 'https') {
      return _fallbackClient.send(request);
    }
    return _sendWithRedirects(
      request,
      request.url,
      request.method,
      Map<String, String>.from(request.headers),
      request.followRedirects ? request.maxRedirects : 0,
    );
  }

  Future<http.StreamedResponse> _sendWithRedirects(
    http.BaseRequest originalRequest,
    Uri uri,
    String method,
    Map<String, String> headers,
    int remainingRedirects,
  ) async {
    final conn = await _getConnection(uri);
    final path = uri.path.isEmpty ? '/' : uri.path;
    final fullPath = uri.hasQuery ? '$path?${uri.query}' : path;
    final authority =
        uri.hasPort && uri.port != 443 ? '${uri.host}:${uri.port}' : uri.host;

    final h2Headers = <Header>[
      Header.ascii(':method', method),
      Header.ascii(':path', fullPath),
      Header.ascii(':scheme', uri.scheme),
      Header.ascii(':authority', authority),
    ];

    var hasAcceptEncoding = false;
    headers.forEach((name, value) {
      final lower = name.toLowerCase();
      if (_forbiddenHeaders.contains(lower)) return;
      if (lower == 'accept-encoding') hasAcceptEncoding = true;
      h2Headers.add(Header.ascii(lower, value));
    });
    if (!hasAcceptEncoding) {
      h2Headers.add(Header.ascii('accept-encoding', 'gzip'));
    }

    final reqBodyBytes =
        method == 'GET' || method == 'HEAD'
            ? const <int>[]
            : await originalRequest.finalize().toBytes();

    final ClientTransportStream stream;
    try {
      stream = conn.makeRequest(h2Headers, endStream: reqBodyBytes.isEmpty);
      if (reqBodyBytes.isNotEmpty) {
        stream.sendData(reqBodyBytes, endStream: true);
      }
    } catch (e) {
      unawaited(_connections.remove((uri.host, uri.hasPort ? uri.port : 443)));
      throw http.ClientException('HTTP/2 makeRequest failed: $e', uri);
    }

    final headersCompleter = Completer<(int, Map<String, String>)>();
    final dataController = StreamController<List<int>>();
    var wireBytes = 0;

    stream.incomingMessages.listen(
      (message) {
        if (message is HeadersStreamMessage) {
          if (headersCompleter.isCompleted) return;
          var statusCode = 0;
          final respHeaders = <String, String>{};
          for (final h in message.headers) {
            final name = ascii.decode(h.name).toLowerCase();
            final value = latin1.decode(h.value);
            if (name == ':status') {
              statusCode = int.tryParse(value) ?? 0;
            } else if (!name.startsWith(':')) {
              final prev = respHeaders[name];
              respHeaders[name] = prev == null ? value : '$prev, $value';
            }
          }
          headersCompleter.complete((statusCode, respHeaders));
        } else if (message is DataStreamMessage) {
          wireBytes += message.bytes.length;
          if (!dataController.isClosed) {
            dataController.add(message.bytes);
          }
        }
      },
      onError: (Object error, StackTrace st) {
        if (!headersCompleter.isCompleted) {
          headersCompleter.completeError(
            http.ClientException('HTTP/2 stream error: $error', uri),
            st,
          );
        }
        if (!dataController.isClosed) {
          dataController.addError(
            http.ClientException('HTTP/2 stream error: $error', uri),
            st,
          );
          dataController.close();
        }
      },
      onDone: () {
        if (!headersCompleter.isCompleted) {
          headersCompleter.completeError(
            http.ClientException('HTTP/2 stream closed without headers', uri),
          );
        }
        if (!dataController.isClosed) {
          dataController.close();
        }
      },
    );

    final (statusCode, respHeaders) = await headersCompleter.future;

    // Handle 3xx redirects if enabled.
    if (remainingRedirects > 0 &&
        (statusCode == 301 ||
            statusCode == 302 ||
            statusCode == 303 ||
            statusCode == 307 ||
            statusCode == 308)) {
      final location = respHeaders['location'];
      if (location != null) {
        await dataController.stream.drain<void>();
        final nextUri = uri.resolve(location);
        final nextMethod = statusCode == 303 ? 'GET' : method;
        final nextHeaders = Map<String, String>.from(headers);
        if (nextUri.origin != uri.origin) {
          nextHeaders.remove('authorization');
          nextHeaders.remove('Authorization');
        }
        return _sendWithRedirects(
          originalRequest,
          nextUri,
          nextMethod,
          nextHeaders,
          remainingRedirects - 1,
        );
      }
    }

    final isGzip =
        (respHeaders['content-encoding'] ?? '').toLowerCase().contains(
          'gzip',
        ) &&
        statusCode != 304 &&
        method != 'HEAD';
    if (isGzip) {
      respHeaders.remove('content-encoding');
      respHeaders.remove('content-length');
    }

    var bodyBytes = 0;
    var outStream = dataController.stream;
    if (isGzip) {
      outStream = outStream.transform(gzip.decoder);
    }
    outStream = outStream.transform(
      StreamTransformer<List<int>, List<int>>.fromHandlers(
        handleData: (chunk, sink) {
          bodyBytes += chunk.length;
          sink.add(chunk);
        },
        handleDone: (sink) {
          BenchMetrics.recordResponse(
            statusCode: statusCode,
            protocol: 'h2',
            wireByteCount: wireBytes,
            bodyByteCount: bodyBytes,
          );
          sink.close();
        },
      ),
    );

    return http.StreamedResponse(
      outStream,
      statusCode,
      contentLength:
          isGzip ? null : int.tryParse(respHeaders['content-length'] ?? ''),
      request: originalRequest,
      headers: respHeaders,
    );
  }

  @override
  void close() {
    for (final connFuture in _connections.values) {
      unawaited(
        connFuture.then((c) => c.terminate()).catchError((Object _) {}),
      );
    }
    _connections.clear();
    _fallbackClient.close();
  }
}

// ---------------------------------------------------------------------------
// 3. FFI libcurl client (curl_multi on dedicated pthread + NativeCallable)
// ---------------------------------------------------------------------------
final class _CurlResponse extends Struct {
  @Int64()
  external int requestId;
  @Int32()
  external int curlCode;
  @Int32()
  external int statusCode;
  @Int32()
  external int httpVersion;
  @Int32()
  external int pad;
  @Int64()
  external int numConnects;
  @Int64()
  external int wireBytes;
  external Pointer<Uint8> headers;
  @Int64()
  external int headersLen;
  external Pointer<Uint8> body;
  @Int64()
  external int bodyLen;
  external Pointer<Uint8> errorMsg;
}

typedef _ResponseCbNative = Void Function(Pointer<_CurlResponse>);

final class LibcurlBenchClient extends http.BaseClient {
  late final DynamicLibrary _lib;
  late final Pointer<Void> Function(
    int httpVersionMode,
    int maxHostConns,
    Pointer<NativeFunction<_ResponseCbNative>> callback,
  )
  _create;
  late final void Function(
    Pointer<Void> handle,
    int requestId,
    Pointer<Uint8> method,
    Pointer<Uint8> url,
    Pointer<Uint8> nulSepHeaders,
    int headerCount,
    Pointer<Uint8> reqBody,
    int reqBodyLen,
    int followRedirects,
    int maxRedirects,
  )
  _submit;
  late final Pointer<Uint8> Function(int size) _alloc;
  late final void Function(Pointer<Uint8> ptr) _free;
  late final void Function(Pointer<_CurlResponse> resp) _responseFree;
  late final void Function(Pointer<Void> handle) _destroy;

  late final NativeCallable<_ResponseCbNative> _callback;
  late final Pointer<Void> _handle;

  int _nextId = 1;
  final Map<int, (http.BaseRequest, Completer<http.StreamedResponse>)>
  _inflight = {};
  bool _closed = false;

  LibcurlBenchClient({
    required String libPath,
    required int httpVersionMode,
    int maxHostConns = 0,
  }) {
    _lib = DynamicLibrary.open(libPath);
    _create = _lib.lookupFunction<
      Pointer<Void> Function(
        Int32,
        Int32,
        Pointer<NativeFunction<_ResponseCbNative>>,
      ),
      Pointer<Void> Function(
        int,
        int,
        Pointer<NativeFunction<_ResponseCbNative>>,
      )
    >('curl_client_create');
    _submit = _lib.lookupFunction<
      Void Function(
        Pointer<Void>,
        Int64,
        Pointer<Uint8>,
        Pointer<Uint8>,
        Pointer<Uint8>,
        Int32,
        Pointer<Uint8>,
        Int64,
        Int32,
        Int32,
      ),
      void Function(
        Pointer<Void>,
        int,
        Pointer<Uint8>,
        Pointer<Uint8>,
        Pointer<Uint8>,
        int,
        Pointer<Uint8>,
        int,
        int,
        int,
      )
    >('curl_client_submit');
    _alloc = _lib.lookupFunction<
      Pointer<Uint8> Function(Int64),
      Pointer<Uint8> Function(int)
    >('pub_curl_alloc');
    _free = _lib.lookupFunction<
      Void Function(Pointer<Uint8>),
      void Function(Pointer<Uint8>)
    >('pub_curl_free');
    _responseFree = _lib.lookupFunction<
      Void Function(Pointer<_CurlResponse>),
      void Function(Pointer<_CurlResponse>)
    >('curl_response_free');
    _destroy = _lib.lookupFunction<
      Void Function(Pointer<Void>),
      void Function(Pointer<Void>)
    >('curl_client_destroy');

    _callback = NativeCallable<_ResponseCbNative>.listener(_onResponse);
    _handle = _create(httpVersionMode, maxHostConns, _callback.nativeFunction);
    if (_handle == nullptr) {
      _callback.close();
      throw StateError(
        'curl_client_create failed for httpVersionMode=$httpVersionMode '
        '(check that libcurl supports the requested HTTP version)',
      );
    }
  }

  static String _protoName(int v) => switch (v) {
    1 => 'h1.0',
    2 => 'h1.1',
    3 => 'h2',
    30 => 'h3',
    _ => 'v$v',
  };

  void _onResponse(Pointer<_CurlResponse> respPtr) {
    try {
      final resp = respPtr.ref;
      final entry = _inflight.remove(resp.requestId);
      if (entry == null) return;
      final (request, completer) = entry;

      if (resp.curlCode != 0) {
        final msg =
            resp.errorMsg == nullptr
                ? 'curl error ${resp.curlCode}'
                : _readCString(resp.errorMsg);
        completer.completeError(http.ClientException(msg, request.url));
        return;
      }

      final respHeaders = <String, String>{};
      if (resp.headers != nullptr && resp.headersLen > 0) {
        final raw = latin1.decode(resp.headers.asTypedList(resp.headersLen));
        for (final line in raw.split('\r\n')) {
          final colon = line.indexOf(':');
          if (colon <= 0) continue;
          final name = line.substring(0, colon).trim().toLowerCase();
          final value = line.substring(colon + 1).trim();
          final prev = respHeaders[name];
          respHeaders[name] = prev == null ? value : '$prev, $value';
        }
      }
      // libcurl transparently decompresses gzip when CURLOPT_ACCEPT_ENCODING
      // is set.
      if ((respHeaders['content-encoding'] ?? '').toLowerCase().contains(
        'gzip',
      )) {
        respHeaders.remove('content-encoding');
        respHeaders.remove('content-length');
      }

      final Uint8List bodyBytes;
      if (resp.body != nullptr && resp.bodyLen > 0) {
        bodyBytes = Uint8List.fromList(resp.body.asTypedList(resp.bodyLen));
      } else {
        bodyBytes = Uint8List(0);
      }

      BenchMetrics.recordResponse(
        statusCode: resp.statusCode,
        protocol: _protoName(resp.httpVersion),
        newConnects: resp.numConnects,
        wireByteCount: resp.wireBytes,
        bodyByteCount: bodyBytes.length,
      );

      completer.complete(
        http.StreamedResponse(
          Stream<List<int>>.value(bodyBytes),
          resp.statusCode,
          contentLength: bodyBytes.length,
          request: request,
          headers: respHeaders,
        ),
      );
    } finally {
      _responseFree(respPtr);
    }
  }

  Pointer<Uint8> _allocCString(String s) {
    final encoded = utf8.encode(s);
    final ptr = _alloc(encoded.length + 1);
    final list = ptr.asTypedList(encoded.length + 1);
    list.setAll(0, encoded);
    list[encoded.length] = 0;
    return ptr;
  }

  String _readCString(Pointer<Uint8> ptr) {
    var len = 0;
    while (ptr[len] != 0) {
      len++;
    }
    return utf8.decode(ptr.asTypedList(len), allowMalformed: true);
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (_closed) {
      throw http.ClientException('Client is closed', request.url);
    }
    final reqId = _nextId++;
    final completer = Completer<http.StreamedResponse>();
    _inflight[reqId] = (request, completer);

    final methodPtr = _allocCString(request.method);
    final urlPtr = _allocCString(request.url.toString());

    final headerBuf = BytesBuilder(copy: false);
    var headerCount = 0;
    request.headers.forEach((name, value) {
      if (name.toLowerCase() == 'accept-encoding') return;
      headerBuf.add(utf8.encode('$name: $value'));
      headerBuf.addByte(0);
      headerCount++;
    });

    final Pointer<Uint8> headersPtr;
    if (headerCount > 0) {
      final hb = headerBuf.toBytes();
      headersPtr = _alloc(hb.length);
      headersPtr.asTypedList(hb.length).setAll(0, hb);
    } else {
      headersPtr = nullptr;
    }

    final reqBody =
        request.method == 'GET' || request.method == 'HEAD'
            ? const <int>[]
            : await request.finalize().toBytes();
    final Pointer<Uint8> bodyPtr;
    if (reqBody.isNotEmpty) {
      bodyPtr = _alloc(reqBody.length);
      bodyPtr.asTypedList(reqBody.length).setAll(0, reqBody);
    } else {
      bodyPtr = nullptr;
    }

    try {
      _submit(
        _handle,
        reqId,
        methodPtr,
        urlPtr,
        headersPtr,
        headerCount,
        bodyPtr,
        reqBody.length,
        request.followRedirects ? 1 : 0,
        request.maxRedirects,
      );
    } finally {
      _free(methodPtr);
      _free(urlPtr);
      if (headersPtr != nullptr) _free(headersPtr);
      if (bodyPtr != nullptr) _free(bodyPtr);
    }

    return completer.future;
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _destroy(_handle);
    _callback.close();
  }
}

// ---------------------------------------------------------------------------
// Entrypoint:
//   PUB_BENCH_CLIENT=... [PUB_BENCH_CURL_LIB=...] pub_bench.exe <pub args>
// ---------------------------------------------------------------------------
Future<void> main(List<String> arguments) async {
  final clientName = Platform.environment['PUB_BENCH_CLIENT'] ?? 'dart_io';
  final envCurlLib = Platform.environment['PUB_BENCH_CURL_LIB'];
  final curlLibPath =
      (envCurlLib != null && envCurlLib.isNotEmpty)
          ? envCurlLib
          : '${File(Platform.resolvedExecutable).parent.path}/libpub_curl.so';
  final maxHostConns =
      int.tryParse(Platform.environment['PUB_BENCH_MAX_HOST_CONNS'] ?? '') ?? 0;

  final http.Client? benchClient = switch (clientName) {
    'dart_io' => DartIoBenchClient(),
    'http2_default' => Http2BenchClient(),
    'http2_tuned' => Http2BenchClient(
      settings: const ClientSettings(
        streamWindowSize: 1 * 1024 * 1024,
        connectionWindowSize: 16 * 1024 * 1024,
        maxFrameSize: 64 * 1024,
      ),
    ),
    'http2_nodelay' => Http2BenchClient(
      tcpNoDelay: true,
      settings: const ClientSettings(
        streamWindowSize: 1 * 1024 * 1024,
        connectionWindowSize: 16 * 1024 * 1024,
        maxFrameSize: 64 * 1024,
      ),
    ),
    'curl_h1' => LibcurlBenchClient(
      libPath: curlLibPath,
      httpVersionMode: 1,
      maxHostConns: maxHostConns,
    ),
    'curl_h2' => LibcurlBenchClient(
      libPath: curlLibPath,
      httpVersionMode: 2,
      maxHostConns: maxHostConns,
    ),
    'curl_h3' => LibcurlBenchClient(
      libPath: curlLibPath,
      httpVersionMode: 3,
      maxHostConns: maxHostConns,
    ),
    'curl_h3_fallback' => LibcurlBenchClient(
      libPath: curlLibPath,
      httpVersionMode: 30,
      maxHostConns: maxHostConns,
    ),
    _ => null,
  };
  if (benchClient == null) {
    stderr.writeln('Unknown PUB_BENCH_CLIENT: $clientName');
    await flushThenExit(2);
    return;
  }

  final sw = Stopwatch()..start();
  var exitCodeValue = 1;
  try {
    exitCodeValue = await withHttpClient(
      () async => await PubCommandRunner().run(arguments),
      client: benchClient,
    );
  } finally {
    benchClient.close();
    sw.stop();
    final metricsJson = BenchMetrics.toJsonLine(
      clientName: clientName,
      totalMs: sw.elapsedMilliseconds,
      exitCode: exitCodeValue,
    );
    stderr.writeln('BENCH_METRICS:$metricsJson');
  }
  await flushThenExit(exitCodeValue);
}
