#!/usr/bin/env python3
# Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
# for details. All rights reserved. Use of this source code is governed by a
# BSD-style license that can be found in the LICENSE file.
"""Interleaved benchmark runner for dart-lang/pub HTTP clients.

Runs AOT-compiled pub_bench.exe across configurable scenarios, concurrency pools,
and HTTP client implementations (dart:io HTTP/1.1, package:http2, and FFI libcurl
HTTP/1.1, HTTP/2, HTTP/3), emitting newline-delimited JSON metrics.
"""

import argparse
import json
import os
import pathlib
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
DEFAULT_BUILD_DIR = REPO_ROOT / "build"
DEFAULT_PUBSPEC = REPO_ROOT / "sample_flutter_app" / "pubspec.yaml"

ALL_CLIENTS = [
    "dart_io",
    "http2_default",
    "http2_tuned",
    "http2_nodelay",
    "curl_h1",
    "curl_h2",
    "curl_h3",
]


def detect_flutter_root(explicit: str | None) -> pathlib.Path:
    if explicit:
        return pathlib.Path(explicit).expanduser().resolve()
    env_val = os.environ.get("FLUTTER_ROOT")
    if env_val:
        return pathlib.Path(env_val).expanduser().resolve()
    flutter_bin = shutil.which("flutter")
    if flutter_bin:
        return pathlib.Path(flutter_bin).resolve().parent.parent
    raise SystemExit(
        "Could not locate Flutter SDK. Set FLUTTER_ROOT or pass --flutter-root."
    )


def detect_dart_root(explicit: str | None, flutter_root: pathlib.Path) -> pathlib.Path:
    if explicit:
        return pathlib.Path(explicit).expanduser().resolve()
    env_val = os.environ.get("DART_ROOT")
    if env_val:
        return pathlib.Path(env_val).expanduser().resolve()
    candidate = flutter_root / "bin" / "cache" / "dart-sdk"
    if candidate.is_dir():
        return candidate
    dart_bin = shutil.which("dart")
    if dart_bin:
        return pathlib.Path(dart_bin).resolve().parent.parent
    raise SystemExit(
        "Could not locate Dart SDK. Set DART_ROOT or pass --dart-root."
    )


def run_pub(
    pub_bench: pathlib.Path,
    base_env: dict[str, str],
    client: str,
    args: list[str],
    cache_dir: pathlib.Path,
    app_dir: pathlib.Path,
    listing_pool: int,
    http_pool: int,
    timeout_s: int,
) -> dict:
    env = base_env.copy()
    env["PUB_BENCH_CLIENT"] = client
    env["PUB_CACHE"] = str(cache_dir)
    env["PUB_BENCH_LISTING_POOL"] = str(listing_pool)
    env["PUB_BENCH_HTTP_POOL"] = str(http_pool)

    t0 = time.perf_counter()
    try:
        proc = subprocess.run(
            [str(pub_bench), *args, f"--directory={app_dir}", "--no-precompile"],
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
            timeout=timeout_s,
        )
    except subprocess.TimeoutExpired:
        wall_ms = int(round((time.perf_counter() - t0) * 1000))
        return {
            "client": client,
            "total_ms": wall_ms,
            "wall_ms": wall_ms,
            "resolve_ms": -1,
            "download_ms": -1,
            "exit_code": -9,
            "error": f"timeout>{timeout_s}s",
            "requests": 0,
            "status_200": 0,
            "status_304": 0,
            "status_other": 0,
            "connects": 0,
            "wire_bytes": 0,
            "body_bytes": 0,
            "protocols": {},
        }

    wall_ms = int(round((time.perf_counter() - t0) * 1000))
    metrics = None
    for line in proc.stderr.splitlines():
        if line.startswith("BENCH_METRICS:"):
            metrics = json.loads(line[len("BENCH_METRICS:") :])

    if proc.returncode != 0 or metrics is None or metrics.get("exit_code") != 0:
        err_tail = "\n".join(proc.stderr.splitlines()[-8:])
        print(
            f"ERROR client={client} rc={proc.returncode} stderr={err_tail}",
            file=sys.stderr,
            flush=True,
        )
        err_code = proc.returncode or (metrics.get("exit_code") if metrics else None) or 1
        return {
            "client": client,
            "total_ms": wall_ms,
            "wall_ms": wall_ms,
            "resolve_ms": -1,
            "download_ms": -1,
            "exit_code": err_code,
            "error": err_tail,
            "requests": 0,
            "status_200": 0,
            "status_304": 0,
            "status_other": 0,
            "connects": 0,
            "wire_bytes": 0,
            "body_bytes": 0,
            "protocols": {},
        }

    metrics["wall_ms"] = wall_ms
    return metrics


def prepare_master(
    pub_bench: pathlib.Path,
    base_env: dict[str, str],
    sample_pubspec: pathlib.Path,
    master_dir: pathlib.Path,
    timeout_s: int,
) -> tuple[pathlib.Path, pathlib.Path]:
    master_cache = master_dir / "cache"
    master_app = master_dir / "app"
    shutil.rmtree(master_cache, ignore_errors=True)
    shutil.rmtree(master_app, ignore_errors=True)
    master_cache.mkdir(parents=True)
    master_app.mkdir(parents=True)
    shutil.copy(sample_pubspec, master_app / "pubspec.yaml")
    m = run_pub(
        pub_bench, base_env, "dart_io", ["get"], master_cache, master_app, 10, 16, timeout_s
    )
    if m.get("exit_code") != 0:
        raise RuntimeError(f"Failed to populate warm master cache: {m}")
    print(
        f"Master warm cache populated: total={m['total_ms']}ms "
        f"reqs={m['requests']} body={m['body_bytes']}B",
        flush=True,
    )
    return master_cache, master_app


def run_scenario(
    out_f,
    pub_bench: pathlib.Path,
    base_env: dict[str, str],
    sample_pubspec: pathlib.Path,
    profile: str,
    scenario_name: str,
    listing_pool: int,
    http_pool: int,
    clients: list[str],
    trials: int,
    master_cache: pathlib.Path,
    master_app: pathlib.Path,
    timeout_s: int,
) -> None:
    print(
        f"\n=== [{profile}] Scenario: {scenario_name} "
        f"(pools={listing_pool}/{http_pool}, trials={trials}) ===",
        flush=True,
    )
    by_client: dict[str, list[dict]] = {c: [] for c in clients}

    for trial in range(trials):
        # Rotate client order each round to cancel CDN / time drift.
        order = clients[trial % len(clients) :] + clients[: trial % len(clients)]
        for client in order:
            with tempfile.TemporaryDirectory(prefix="pub_bench_work_") as tmp:
                work = pathlib.Path(tmp)
                app_dir = work / "app"
                cache_dir = work / "cache"
                app_dir.mkdir()
                shutil.copy(sample_pubspec, app_dir / "pubspec.yaml")

                if scenario_name == "cold_nolock":
                    cache_dir.mkdir()
                    args = ["get"]
                elif scenario_name == "cold_locked":
                    cache_dir.mkdir()
                    shutil.copy(master_app / "pubspec.lock", app_dir / "pubspec.lock")
                    args = ["get"]
                elif scenario_name == "warm_304":
                    shutil.copytree(master_cache, cache_dir, symlinks=True)
                    shutil.copy(master_app / "pubspec.lock", app_dir / "pubspec.lock")
                    args = ["upgrade"]
                elif scenario_name == "warm_200":
                    shutil.copytree(master_cache, cache_dir, symlinks=True)
                    shutil.rmtree(cache_dir / "hosted" / "pub.dev" / ".cache", ignore_errors=True)
                    shutil.copy(master_app / "pubspec.lock", app_dir / "pubspec.lock")
                    args = ["upgrade"]
                else:
                    raise ValueError(f"Unknown scenario: {scenario_name}")

                m = run_pub(
                    pub_bench,
                    base_env,
                    client,
                    args,
                    cache_dir,
                    app_dir,
                    listing_pool,
                    http_pool,
                    timeout_s,
                )
                m["profile"] = profile
                m["scenario"] = scenario_name
                m["listing_pool"] = listing_pool
                m["http_pool"] = http_pool
                m["trial"] = trial
                by_client[client].append(m)
                out_f.write(json.dumps(m) + "\n")
                out_f.flush()

                status_tag = "OK" if m.get("exit_code") == 0 else f"ERR({m.get('exit_code')})"
                print(
                    f"  t{trial} {client:14s} {status_tag:7s} tot={m['total_ms']:6d}ms "
                    f"res={m['resolve_ms']:5d}ms dl={m['download_ms']:6d}ms "
                    f"conns={m['connects']} proto={m['protocols']}",
                    flush=True,
                )
            time.sleep(0.1)

    print(
        f"--- Summary [{profile}] {scenario_name} ({listing_pool}/{http_pool}) ---",
        flush=True,
    )
    for c in clients:
        rows = by_client[c]
        ok = [r for r in rows if r.get("exit_code") == 0]
        if not ok:
            print(f"  {c:14s} ALL FAILED ({len(rows)} runs)", flush=True)
            continue
        # Right-censored timeouts sort above completed times for median calculation.
        sortable_tots = [
            r["total_ms"] if r.get("exit_code") == 0 else timeout_s * 1000 + 1
            for r in rows
        ]
        tot_med = statistics.median(sortable_tots)
        res_med = statistics.median(r["resolve_ms"] for r in ok)
        dl_med = statistics.median(r["download_ms"] for r in ok)
        mn = min(r["total_ms"] for r in rows)
        mx = max(r["total_ms"] for r in rows)
        r0 = ok[0]
        fail_note = f" ({len(rows) - len(ok)}/{len(rows)} failed)" if len(ok) < len(rows) else ""
        print(
            f"  {c:14s} median={tot_med:6.0f}ms (min={mn:5d}, max={mx:5d}){fail_note} | "
            f"resolve={res_med:5.0f}ms dl={dl_med:6.0f}ms | reqs={r0['requests']} "
            f"(200={r0['status_200']},304={r0['status_304']},oth={r0['status_other']}) "
            f"conns={r0['connects']} proto={r0['protocols']}",
            flush=True,
        )


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--profile", default="fast", help="Profile label written to JSONL.")
    ap.add_argument("--out", required=True, type=pathlib.Path, help="Output JSONL path (appends unless --truncate).")
    ap.add_argument("--truncate", action="store_true", help="Overwrite --out instead of appending.")
    ap.add_argument("--trials", type=int, default=3, help="Interleaved trials per cell.")
    ap.add_argument("--timeout", type=int, default=180, help="Per-trial timeout in seconds.")
    ap.add_argument("--clients", default=",".join(ALL_CLIENTS), help="Comma-separated client names.")
    ap.add_argument(
        "--matrix",
        default="cold_nolock:10:16,cold_locked:10:16,warm_304:10:16,warm_200:10:16,cold_nolock:64:64,warm_304:64:64,warm_200:64:64",
        help="Comma-separated scenario:listing_pool:http_pool tuples.",
    )
    ap.add_argument("--offline-floor", action="store_true", help="Also measure --offline warm CPU/disk floor.")
    ap.add_argument("--build-dir", type=pathlib.Path, default=DEFAULT_BUILD_DIR)
    ap.add_argument("--pubspec", type=pathlib.Path, default=DEFAULT_PUBSPEC)
    ap.add_argument("--master-dir", type=pathlib.Path, default=None, help="Directory holding pre-warmed cache/ and app/.")
    ap.add_argument("--prepare-master", action="store_true", help="Populate --master-dir before running (or exit if --matrix is empty).")
    ap.add_argument("--flutter-root", default=None)
    ap.add_argument("--dart-root", default=None)
    args = ap.parse_args()

    pub_bench = args.build_dir / "pub_bench.exe"
    curl_lib = args.build_dir / "libpub_curl.so"
    if not pub_bench.is_file():
        raise SystemExit(f"Missing {pub_bench}. Run ./scripts/setup.sh first.")

    flutter_root = detect_flutter_root(args.flutter_root)
    dart_root = detect_dart_root(args.dart_root, flutter_root)

    base_env = os.environ.copy()
    base_env["FLUTTER_ROOT"] = str(flutter_root)
    base_env["DART_ROOT"] = str(dart_root)
    if curl_lib.is_file():
        base_env["PUB_BENCH_CURL_LIB"] = str(curl_lib)

    master_dir = args.master_dir or (args.build_dir / "master_warm")
    if args.prepare_master or not (master_dir / "cache").is_dir() or not (master_dir / "app" / "pubspec.lock").is_file():
        master_cache, master_app = prepare_master(
            pub_bench, base_env, args.pubspec, master_dir, args.timeout
        )
    else:
        master_cache = master_dir / "cache"
        master_app = master_dir / "app"

    if not args.matrix.strip() and not args.offline_floor:
        return

    clients = [c.strip() for c in args.clients.split(",") if c.strip()]
    args.out.parent.mkdir(parents=True, exist_ok=True)
    mode = "w" if args.truncate else "a"

    with args.out.open(mode) as out_f:
        if args.offline_floor:
            print(f"\n=== [{args.profile}] Offline warm floor (0 HTTP requests) ===", flush=True)
            offline_runs = []
            for trial in range(args.trials):
                with tempfile.TemporaryDirectory(prefix="pub_bench_off_") as tmp:
                    work = pathlib.Path(tmp)
                    (work / "app").mkdir()
                    shutil.copy(args.pubspec, work / "app" / "pubspec.yaml")
                    shutil.copytree(master_cache, work / "cache", symlinks=True)
                    m = run_pub(
                        pub_bench,
                        base_env,
                        "dart_io",
                        ["get", "--offline"],
                        work / "cache",
                        work / "app",
                        10,
                        16,
                        args.timeout,
                    )
                    m["profile"] = args.profile
                    m["scenario"] = "offline_warm_nolock"
                    m["trial"] = trial
                    offline_runs.append(m)
                    out_f.write(json.dumps(m) + "\n")
                    out_f.flush()
            print(
                f"  median total={statistics.median(r['total_ms'] for r in offline_runs):.0f}ms "
                f"(resolve={statistics.median(r['resolve_ms'] for r in offline_runs):.0f}ms, "
                f"dl={statistics.median(r['download_ms'] for r in offline_runs):.0f}ms)",
                flush=True,
            )

        for item in args.matrix.split(","):
            item = item.strip()
            if not item:
                continue
            scen, lp, hp = item.split(":")
            run_scenario(
                out_f,
                pub_bench,
                base_env,
                args.pubspec,
                args.profile,
                scen,
                int(lp),
                int(hp),
                clients,
                args.trials,
                master_cache,
                master_app,
                args.timeout,
            )


if __name__ == "__main__":
    main()
