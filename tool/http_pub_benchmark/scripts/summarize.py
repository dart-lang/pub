#!/usr/bin/env python3
# Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
# for details. All rights reserved. Use of this source code is governed by a
# BSD-style license that can be found in the LICENSE file.
"""Regenerate summary tables directly from benchmark JSONL files."""

import argparse
import collections
import json
import pathlib
import statistics

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent

CLIENT_ORDER = [
    "dart_io",
    "http2_default",
    "http2_tuned",
    "http2_nodelay",
    "curl_h1",
    "curl_h2",
    "curl_h3",
]

SCENARIO_ORDER = [
    "offline_warm_nolock",
    "cold_nolock",
    "cold_locked",
    "warm_304",
    "warm_200",
]

SCENARIO_LABELS = {
    "offline_warm_nolock": "Offline warm (`--offline`)",
    "cold_nolock": "Cold, no lockfile (`pub get`)",
    "cold_locked": "Cold, with lockfile (`pub get`)",
    "warm_304": "Warm, ETag `304` (`pub upgrade`)",
    "warm_200": "Warm pkgs, cold `.cache/` (`pub upgrade`)",
}


def load_rows(paths: list[pathlib.Path]) -> list[dict]:
    rows = []
    for p in paths:
        for line in p.open():
            line = line.strip()
            if not line:
                continue
            rows.append(json.loads(line))
    return rows


def cell_stats(rows: list[dict]) -> dict:
    ok = [r for r in rows if r.get("exit_code") == 0]
    errs = [r for r in rows if r.get("exit_code") != 0]
    all_tots = sorted(r["total_ms"] for r in rows)
    max_raw = all_tots[-1]
    # Right-censor failed runs so early crashes cannot pull the median down while
    # preserving right-censored medians when <50% of trials time out.
    censored = sorted(
        r["total_ms"] if r.get("exit_code") == 0 else max(r["total_ms"], max_raw + 1)
        for r in rows
    )
    if ok:
        med_all = int(round(statistics.median(censored)))
        med_res = int(round(statistics.median(r["resolve_ms"] for r in ok)))
        med_dl = int(round(statistics.median(r["download_ms"] for r in ok)))
        r0 = ok[0]
        return {
            "n": len(rows),
            "ok": len(ok),
            "errs": [e.get("error", "") for e in errs],
            "med": med_all,
            "min": min(all_tots),
            "max": max(all_tots),
            "res": med_res,
            "dl": med_dl,
            "reqs": r0.get("requests", 0),
            "s200": r0.get("status_200", 0),
            "s304": r0.get("status_304", 0),
            "conns": r0.get("connects", 0),
            "wire_bytes": r0.get("wire_bytes", 0),
            "body_bytes": r0.get("body_bytes", 0),
        }
    return {
        "n": len(rows),
        "ok": 0,
        "errs": [e.get("error", "") for e in errs],
        "med": None,
        "min": min(all_tots),
        "max": max(all_tots),
    }


def pct_delta(val: int, base: int) -> str:
    pct = round((val - base) * 100.0 / base)
    if pct > 0:
        return f"+{pct}%"
    return f"{pct}%"


def print_profile(profile: str, rows: list[dict]) -> None:
    print(f"## Profile: `{profile}`\n")

    offline = [r for r in rows if r.get("scenario") == "offline_warm_nolock"]
    if offline:
        st = cell_stats(offline)
        print(
            f"- Offline warm floor (`n={st['n']}`): **{st['med']:,} ms** "
            f"(range {st['min']:,}–{st['max']:,} ms; resolve {st['res']:,} ms / dl {st['dl']:,} ms)\n"
        )

    by_pools: dict[tuple[int, int], list[dict]] = collections.defaultdict(list)
    for r in rows:
        if r.get("scenario") == "offline_warm_nolock":
            continue
        by_pools[(r.get("listing_pool", 10), r.get("http_pool", 16))].append(r)

    for pools in sorted(by_pools):
        lp, hp = pools
        prows = by_pools[pools]
        present_clients = [
            c for c in CLIENT_ORDER if any(r["client"] == c for r in prows)
        ]
        present_scens = [
            s for s in SCENARIO_ORDER if any(r["scenario"] == s for r in prows)
        ]

        print(f"### Pools `{lp}/{hp}`\n")
        header = "| Scenario | " + " | ".join(f"`{c}`" for c in present_clients) + " |"
        sep = "|---|" + "|".join("---:" for _ in present_clients) + "|"
        print(header)
        print(sep)

        for scen in present_scens:
            srows = [r for r in prows if r["scenario"] == scen]
            base_rows = [r for r in srows if r["client"] == "dart_io"]
            base_med = cell_stats(base_rows)["med"] if base_rows else None

            cells = [SCENARIO_LABELS.get(scen, scen)]
            for cli in present_clients:
                crows = [r for r in srows if r["client"] == cli]
                if not crows:
                    cells.append("—")
                    continue
                st = cell_stats(crows)
                if st["ok"] == 0:
                    err = st["errs"][0] if st["errs"] else "failed"
                    cells.append(f"**{err}** *(0/{st['n']})*")
                    continue
                delta = ""
                if base_med and cli != "dart_io":
                    delta = f"{pct_delta(st['med'], base_med)}, "
                extra = ""
                if st["ok"] < st["n"]:
                    extra = f" *({st['n'] - st['ok']}/{st['n']} {st['errs'][0]})*"
                cells.append(
                    f"**{st['med']:,}** ({delta}{st['res']:,} / {st['dl']:,}){extra}"
                )
            print("| " + " | ".join(cells) + " |")
        print()


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument(
        "files",
        nargs="*",
        type=pathlib.Path,
        help="JSONL files to summarize (defaults to results/fast_baseline.jsonl and profile*.jsonl).",
    )
    args = ap.parse_args()
    files = args.files or sorted(
        p
        for p in (REPO_ROOT / "results").glob("*.jsonl")
        if not p.name.startswith("probes_")
    )
    rows = load_rows(files)
    by_profile: dict[str, list[dict]] = collections.defaultdict(list)
    for r in rows:
        by_profile[r.get("profile", "fast")].append(r)

    profile_order = [
        "fast_1.5ms",
        "rtt100_50m_0loss",
        "rtt150_35m_1loss",
        "rtt150_35m_1loss_cubic",
    ]
    ordered = [p for p in profile_order if p in by_profile] + [
        p for p in sorted(by_profile) if p not in profile_order
    ]
    for prof in ordered:
        print_profile(prof, by_profile[prof])


if __name__ == "__main__":
    main()
