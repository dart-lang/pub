#!/usr/bin/env bash
# Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
# for details. All rights reserved. Use of this source code is governed by a
# BSD-style license that can be found in the LICENSE file.
#
# Run a command inside an unprivileged two-netns veth topology with kernel tc-netem
# shaping and a transparent TCP (BBR or CUBIC) + raw UDP (QUIC) relay to live pub.dev:443.
#
# Usage:
#   run_in_netem.sh <up_netem_args> <down_netem_args> <bbr|cubic> -- <cmd...>
#
# Example (100ms RTT, 50 Mbps down / 20 Mbps up, 0% loss, BBR):
#   ./scripts/run_in_netem.sh \
#     "delay 50ms rate 20mbit limit 4000" \
#     "delay 50ms rate 50mbit limit 4000" \
#     bbr -- python3 scripts/run_bench.py ...
set -euo pipefail

if [[ $# -lt 4 ]]; then
  echo "Usage: $0 <up_netem_args> <down_netem_args> <bbr|cubic> -- <cmd...>" >&2
  exit 2
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RELAY="${PUB_BENCH_RELAY:-$REPO_ROOT/build/netns_relay}"

if [[ ! -x "$RELAY" ]]; then
  echo "Missing relay binary at $RELAY. Run ./scripts/setup.sh first." >&2
  exit 1
fi

UP_NETEM="$1"
DOWN_NETEM="$2"
CC_ALGO="$3"
shift 3
if [[ "$CC_ALGO" != "bbr" && "$CC_ALGO" != "cubic" ]]; then
  echo "Invalid congestion control algorithm '$CC_ALGO' (expected 'bbr' or 'cubic')." >&2
  exit 2
fi
if [[ "${1:-}" == "--" ]]; then shift; fi
if [[ $# -eq 0 ]]; then
  echo "Missing command to execute inside netem namespace." >&2
  exit 2
fi

PUB_IP="${PUB_DEV_IP:-$(getent ahostsv4 pub.dev | awk 'NR==1{print $1}')}"
if [[ -z "$PUB_IP" ]]; then
  echo "Failed to resolve pub.dev IPv4 address (set PUB_DEV_IP to override)." >&2
  exit 1
fi

WORK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/pub_netem_XXXXXX")"
SOCK="$WORK_TMP/relay.sock"
RELAY_OUT="$WORK_TMP/relay.out"
RELAY_ERR="$WORK_TMP/relay.err"

"$RELAY" server "$SOCK" "$PUB_IP" 443 "$CC_ALGO" >"$RELAY_OUT" 2>"$RELAY_ERR" &
RELAY_PID=$!

stop_relay() {
  if kill -0 "$RELAY_PID" 2>/dev/null; then
    kill -TERM "$RELAY_PID" 2>/dev/null || true
    wait "$RELAY_PID" 2>/dev/null || true
  fi
}

cleanup() {
  stop_relay
  rm -rf "$WORK_TMP"
}
trap cleanup EXIT

for _ in $(seq 1 100); do
  if [[ -s "$RELAY_OUT" ]] && grep -q "^READY$" "$RELAY_OUT"; then
    break
  fi
  if ! kill -0 "$RELAY_PID" 2>/dev/null; then
    break
  fi
  sleep 0.05
done

if ! grep -q "^READY$" "$RELAY_OUT" 2>/dev/null; then
  echo "Relay did not become READY" >&2
  cat "$RELAY_ERR" >&2 || true
  exit 1
fi

export UP_NETEM DOWN_NETEM SOCK RELAY WORK_TMP
set +e
unshare -Urm bash -c '
set -euo pipefail
PATH=/sbin:/usr/sbin:$PATH

NS_DIR="$WORK_TMP/ns"
mkdir -p "$NS_DIR"
mount -t tmpfs tmpfs "$NS_DIR"
touch "$NS_DIR/ns_c" "$NS_DIR/ns_s"
unshare --net="$NS_DIR/ns_c" true
unshare --net="$NS_DIR/ns_s" true

nsenter --net="$NS_DIR/ns_c" ip link add veth_c mtu 1500 type veth peer name veth_s mtu 1500
nsenter --net="$NS_DIR/ns_c" ip link set veth_s netns "$NS_DIR/ns_s"

MAC_C="$(nsenter --net="$NS_DIR/ns_c" ip -o link show veth_c | awk '\''{for(i=1;i<=NF;i++) if($i=="link/ether") print $(i+1)}'\'')"
MAC_S="$(nsenter --net="$NS_DIR/ns_s" ip -o link show veth_s | awk '\''{for(i=1;i<=NF;i++) if($i=="link/ether") print $(i+1)}'\'')"

nsenter --net="$NS_DIR/ns_c" bash -c "
  PATH=/sbin:/usr/sbin:\$PATH
  ip link set lo up
  ip link set veth_c up
  ip addr add 10.200.0.1/24 dev veth_c
  ip neigh replace 10.200.0.2 lladdr $MAC_S nud permanent dev veth_c
  ethtool -K veth_c gso off gro off tso off >/dev/null 2>&1 || true
  tc qdisc add dev veth_c root netem $UP_NETEM
"

nsenter --net="$NS_DIR/ns_s" bash -c "
  PATH=/sbin:/usr/sbin:\$PATH
  ip link set lo up
  ip link set veth_s up
  ip addr add 10.200.0.2/24 dev veth_s
  ip neigh replace 10.200.0.1 lladdr $MAC_C nud permanent dev veth_s
  ethtool -K veth_s gso off gro off tso off >/dev/null 2>&1 || true
  tc qdisc add dev veth_s root netem $DOWN_NETEM
"

nsenter --net="$NS_DIR/ns_s" "$RELAY" sendfds "$SOCK" 10.200.0.2 443 >/dev/null

HOSTS_FILE="$NS_DIR/hosts"
printf "127.0.0.1 localhost\n10.200.0.2 pub.dev\n" > "$HOSTS_FILE"
mount --bind "$HOSTS_FILE" /etc/hosts

nsenter --net="$NS_DIR/ns_c" "$@"
' -- "$@"
CMD_RC=$?
set -e

stop_relay
if [[ -s "$RELAY_ERR" ]]; then
  cat "$RELAY_ERR" >&2
  if grep -Eq 'cc_fail=[1-9]' "$RELAY_ERR"; then
    echo "ERROR: relay failed to set TCP_CONGESTION=$CC_ALGO on one or more sockets" >&2
    exit 1
  fi
fi
exit "$CMD_RC"
