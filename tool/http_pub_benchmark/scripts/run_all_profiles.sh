#!/usr/bin/env bash
# Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
# for details. All rights reserved. Use of this source code is governed by a
# BSD-style license that can be found in the LICENSE file.
#
# Reproduce the full benchmark matrix across all network profiles into a fresh directory.
#
# Usage:
#   FLUTTER_ROOT=/path/to/flutter ./scripts/run_all_profiles.sh [out_dir]
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${1:-$REPO_ROOT/build/results_repro}"
MASTER_DIR="$REPO_ROOT/build/master_warm"
mkdir -p "$OUT_DIR"

echo "=== 0. Populating warm master cache on direct network ==="
python3 "$REPO_ROOT/scripts/run_bench.py" \
  --master-dir "$MASTER_DIR" --prepare-master \
  --out "$OUT_DIR/fast_baseline.jsonl" --matrix ""

echo "=== 1. Direct / fast network baseline (5 trials/cell) ==="
python3 "$REPO_ROOT/scripts/run_bench.py" \
  --profile "fast_1.5ms" \
  --out "$OUT_DIR/fast_baseline.jsonl" --truncate \
  --master-dir "$MASTER_DIR" \
  --trials 5 --offline-floor \
  --clients "dart_io,http2_default,http2_tuned,curl_h1,curl_h2,curl_h3" \
  --matrix "cold_nolock:10:16,cold_locked:10:16,warm_304:10:16,warm_200:10:16,cold_nolock:64:64,warm_304:64:64,warm_200:64:64"

if [[ "$(uname -s)" != "Linux" ]]; then
  echo "Skipping Linux tc-netem profiles on $(uname -s)."
  exit 0
fi

echo "=== 2. Profile 1: 100ms RTT, 50/20 Mbps, 0% loss, BBR (3 trials/cell) ==="
rm -f "$OUT_DIR/profile1_rtt100_50m_0loss.jsonl"
"$REPO_ROOT/scripts/run_in_netem.sh" \
  "delay 50ms rate 20mbit limit 4000" \
  "delay 50ms rate 50mbit limit 4000" \
  bbr -- bash -c "
  python3 '$REPO_ROOT/scripts/run_bench.py' \
    --profile 'rtt100_50m_0loss' \
    --out '$OUT_DIR/profile1_rtt100_50m_0loss.jsonl' \
    --master-dir '$MASTER_DIR' --trials 3 --timeout 120 \
    --clients 'dart_io,http2_tuned,http2_nodelay,curl_h1,curl_h2,curl_h3' \
    --matrix 'cold_nolock:10:16,warm_304:10:16,warm_304:64:64'
  python3 '$REPO_ROOT/scripts/run_bench.py' \
    --profile 'rtt100_50m_0loss' \
    --out '$OUT_DIR/profile1_rtt100_50m_0loss.jsonl' \
    --master-dir '$MASTER_DIR' --trials 3 --timeout 120 \
    --clients 'dart_io,http2_nodelay,curl_h1,curl_h2,curl_h3' \
    --matrix 'cold_nolock:64:64,warm_200:10:16,warm_200:64:64'
  python3 '$REPO_ROOT/scripts/run_bench.py' \
    --profile 'rtt100_50m_0loss' \
    --out '$OUT_DIR/profile1_rtt100_50m_0loss.jsonl' \
    --master-dir '$MASTER_DIR' --trials 3 --timeout 120 \
    --clients 'http2_default' \
    --matrix 'warm_304:10:16,warm_200:10:16'
"

echo "=== 3. Profile 2A: 150ms RTT, 35/10 Mbps, 1% RT loss, BBR (3 trials/cell) ==="
rm -f "$OUT_DIR/profile2_rtt150_35m_1loss.jsonl"
"$REPO_ROOT/scripts/run_in_netem.sh" \
  "delay 75ms loss 0.5% rate 10mbit limit 4000" \
  "delay 75ms loss 0.5% rate 35mbit limit 4000" \
  bbr -- python3 "$REPO_ROOT/scripts/run_bench.py" \
    --profile "rtt150_35m_1loss" \
    --out "$OUT_DIR/profile2_rtt150_35m_1loss.jsonl" \
    --master-dir "$MASTER_DIR" --trials 3 --timeout 120 \
    --clients "dart_io,http2_nodelay,curl_h1,curl_h2,curl_h3" \
    --matrix "cold_nolock:10:16,cold_nolock:64:64,warm_304:10:16,warm_304:64:64,warm_200:10:16,warm_200:64:64"

echo "=== 4. Profile 2B: 150ms RTT, 35/10 Mbps, 1% RT loss, CUBIC origin (cold_nolock 10/16) ==="
"$REPO_ROOT/scripts/run_in_netem.sh" \
  "delay 75ms loss 0.5% rate 10mbit limit 4000" \
  "delay 75ms loss 0.5% rate 35mbit limit 4000" \
  cubic -- python3 "$REPO_ROOT/scripts/run_bench.py" \
    --profile "rtt150_35m_1loss_cubic" \
    --out "$OUT_DIR/profile2_rtt150_35m_1loss.jsonl" \
    --master-dir "$MASTER_DIR" --trials 3 --timeout 180 \
    --clients "dart_io,http2_nodelay,curl_h1,curl_h2,curl_h3" \
    --matrix "cold_nolock:10:16"

echo "=== Summary ==="
python3 "$REPO_ROOT/scripts/summarize.py" "$OUT_DIR"/*.jsonl
