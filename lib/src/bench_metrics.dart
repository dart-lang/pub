// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:convert';

final class BenchMetrics {
  BenchMetrics._();

  static int resolveMs = 0;
  static int downloadMs = 0;
  static int requests = 0;
  static int status200 = 0;
  static int status304 = 0;
  static int statusOther = 0;
  static int connects = 0;
  static int wireBytes = 0;
  static int bodyBytes = 0;
  static final Map<String, int> protocols = <String, int>{};

  static void recordResponse({
    required int statusCode,
    required String protocol,
    int newConnects = 0,
    int wireByteCount = 0,
    int bodyByteCount = 0,
  }) {
    requests++;
    if (statusCode == 200) {
      status200++;
    } else if (statusCode == 304) {
      status304++;
    } else {
      statusOther++;
    }
    connects += newConnects;
    wireBytes += wireByteCount;
    bodyBytes += bodyByteCount;
    protocols[protocol] = (protocols[protocol] ?? 0) + 1;
  }

  static String toJsonLine({
    required String clientName,
    required int totalMs,
    required int exitCode,
  }) => jsonEncode({
    'client': clientName,
    'exit_code': exitCode,
    'total_ms': totalMs,
    'resolve_ms': resolveMs,
    'download_ms': downloadMs,
    'requests': requests,
    'status_200': status200,
    'status_304': status304,
    'status_other': statusOther,
    'connects': connects,
    'wire_bytes': wireBytes,
    'body_bytes': bodyBytes,
    'protocols': protocols,
  });
}
