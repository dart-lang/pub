#!/usr/bin/env bash
# Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
# for details. All rights reserved. Use of this source code is governed by a
# BSD-style license that can be found in the LICENSE file.
set -euo pipefail

BENCH_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PUB_ROOT="$(cd "$BENCH_ROOT/../.." && pwd)"
BUILD_DIR="${PUB_BENCH_BUILD_DIR:-$BENCH_ROOT/build}"
DART_BIN="${DART_BIN:-dart}"

mkdir -p "$BUILD_DIR"

echo "==> 1. Compiling AOT benchmark binary ($BUILD_DIR/pub_bench.exe) from $PUB_ROOT"
(
  cd "$PUB_ROOT"
  "$DART_BIN" pub get
  "$DART_BIN" compile exe tool/http_pub_benchmark/pub_bench.dart -o "$BUILD_DIR/pub_bench.exe"
)

echo "==> 2. Compiling FFI libcurl wrapper ($BUILD_DIR/libpub_curl.so)"
if command -v pkg-config >/dev/null 2>&1 && pkg-config --exists libcurl; then
  CURL_CFLAGS=($(pkg-config --cflags libcurl))
  CURL_LIBS=($(pkg-config --libs libcurl))
else
  CURL_CFLAGS=()
  CURL_LIBS=(-lcurl)
fi
cc -O2 -Wall -Wextra -shared -fPIC \
  "${CURL_CFLAGS[@]}" \
  "$BENCH_ROOT/native/pub_curl.c" \
  -o "$BUILD_DIR/libpub_curl.so" \
  "${CURL_LIBS[@]}" -pthread

if [[ "$(uname -s)" == "Linux" ]]; then
  echo "==> 3. Compiling unprivileged netns TCP/UDP relay ($BUILD_DIR/netns_relay)"
  cc -O2 -Wall -Wextra -pthread \
    "$BENCH_ROOT/native/netns_relay.c" \
    -o "$BUILD_DIR/netns_relay"
else
  echo "==> 3. Skipping netns_relay (Linux-only; tc-netem requires Linux namespaces)"
fi

echo "==> Build complete:"
ls -lh "$BUILD_DIR/pub_bench.exe" "$BUILD_DIR/libpub_curl.so" \
  $([[ -f "$BUILD_DIR/netns_relay" ]] && echo "$BUILD_DIR/netns_relay")
