# HTTP/1.1 vs HTTP/2 vs HTTP/3 Benchmarks for `dart pub`

Benchmarks and reproduction harness comparing HTTP client stacks for [`dart-lang/pub`](https://github.com/dart-lang/pub) against live `pub.dev` across four network profiles:

- **`dart_io`** — stock `dart:io` `HttpClient` via `package:http` `IOClient` (HTTP/1.1)
- **`package:http2` (`3.2.0`)** — pure-Dart HTTP/2 in three configurations:
  - `http2_default`: default `ClientSettings` (64 KiB stream/connection windows, Nagle enabled)
  - `http2_tuned`: 1 MiB stream / 16 MiB connection / 64 KiB max frame windows (Nagle enabled)
  - `http2_nodelay`: tuned windows + `SocketOption.tcpNoDelay = true`
- **FFI `libcurl` (`8.23.0`)** — `curl_multi` running on a dedicated `pthread` with `dart:ffi` `NativeCallable.listener`:
  - `curl_h1`: HTTP/1.1 (control to separate C/OpenSSL threading from protocol changes)
  - `curl_h2`: HTTP/2 (`CURL_HTTP_VERSION_2TLS` + `CURLPIPE_MULTIPLEX` + `CURLOPT_PIPEWAIT`)
  - `curl_h3`: HTTP/3 over QUIC (`CURL_HTTP_VERSION_3ONLY`, `ngtcp2`/`nghttp3`)

## Key Findings

1. **At `pub`'s current concurrency limits (`Pool(10)` listings / `Pool(16)` global HTTP), HTTP/2 is a mixed bag rather than a clear win:**
   - **Low-RTT gigabit (~1.5 ms RTT):** HTTP/2 adds **~0%** over HTTP/1.1 at `10/16` (`curl_h1` vs `curl_h2` within 1–4% across scenarios). The 13–21% cold-cache win of `libcurl` over `dart:io` comes from offloading TLS, gzip, and socket I/O onto a background C thread while the main Dart isolate is saturated with `.tar.gz` extraction and hashing.
   - **High-RTT clean link (100 ms RTT, 50/20 Mbps, 0% loss, BBR):** HTTP/2 is **7–10% faster** on cold downloads, **~0%** on warm ETag `304`, and **4–5% slower** on warm `200` listings.
   - **High-RTT lossy link (150 ms RTT, 35/10 Mbps, 1% RT loss, BBR):** HTTP/2 is **6–11% faster** on cold downloads, **0% to +8%** on warm `304`, and **17–19% slower** on warm `200` listings due to single-connection TCP head-of-line blocking.
   - **Lossy link with a TCP CUBIC origin or proxy (150 ms RTT, 1% RT loss):** Single-connection HTTP/2 collapses (**151–157 s**, **2.5–2.6×** slower than `dart_io` at **60.0 s** and **2.3–2.4×** slower than `curl_h1` at **65.3 s**). `pub.dev` itself uses BBR on Google Front End, so this primarily affects private/corporate package servers or TLS-terminating proxies running CUBIC.

2. **Raising concurrency (`10/16` → `64/64`) is the biggest lever on high-RTT links — and where multiplexing pays off:**
   - Lifting `pub`'s pools alone cuts `warm_304` roughly in half at 100 ms RTT (**~1.9 s → ~0.9–1.08 s**) and by **28–54%** within each client at 150 ms RTT + 1% loss (`dart_io` -28%, `curl_h1` -37%, `http2_nodelay` -47%, `curl_h2` -52%, `curl_h3` -54%).
   - At `64/64` on a lossy 150 ms link, opening 64 HTTP/1.1 connections triggers handshake packet drops (`dart_io` **1,955 ms**, `curl_h1` **1,777 ms**), whereas single-connection HTTP/2 avoids 63 extra TCP+TLS handshakes (**1,417–1,449 ms**, **-26% to -28%** vs `dart_io 64/64`, **-47% to -48%** vs stock `dart_io 10/16`).

3. **HTTP/3 (QUIC) is the only transport that never regresses under degraded networks and wins clearly under packet loss or lifted concurrency:**
   - Avoids TCP head-of-line blocking (beating HTTP/2 by **15.5–17%** at `10/16` and **15.5–18%** at `64/64` on lossy `warm_200`), uses a 1-RTT handshake, and at `64/64` on 150 ms / 1% loss beats stock `pub` (`dart_io 10/16`) by **-24%** cold, **-57%** warm `304`, and **-43%** warm `200`.

4. **Two severe `package:http2` footguns appear immediately at ≥100 ms RTT** (invisible on local/low-RTT networks):
   - **Default 64 KiB flow-control windows (`http2_default`)** stall past the **120 s timeout** on cold downloads when bandwidth-delay product exceeds 64 KiB (`50 Mbps × 100 ms ≈ 625 KB`).
   - **Nagle's algorithm is left enabled by `SecureSocket.connect`:** omitting `socket.setOption(SocketOption.tcpNoDelay, true)` adds **+1,342 ms (+71%)** on `warm_304` (**3,242 ms → 1,900 ms**) and **+1,682 ms (+18%)** on `cold_nolock` (**11,045 ms → 9,363 ms**) at 100 ms RTT. Once `TCP_NODELAY` and larger windows (`http2 3.2.0`) are configured, pure-Dart `package:http2` tracks `libcurl` HTTP/2 within **~0–10%** across the high-RTT profiles.

5. **Practical takeaways for `pub` / `pub.dev`:**
   - **Highest short-term ROI without changing HTTP stacks:** increase `HostedSource` listing concurrency modestly (or add a recent-publishes/delta endpoint to avoid 130+ per-package RTTs altogether) and finish ETag parse-dedup/expiry improvements ([`dart-lang/pub#4954`](https://github.com/dart-lang/pub/pull/4954), [`#4955`](https://github.com/dart-lang/pub/pull/4955)).
   - **If adopting a native transport:** target **HTTP/3 (QUIC)** (via platform HTTP clients or `libcurl`+QUIC) rather than HTTP/2-only over TCP, so `pub` captures single-connection high-concurrency wins without TCP head-of-line blocking or CUBIC regressions.

---

## Summary Across Network Profiles

| Profile | `dart_io` `10/16` (stock `pub`) | `http2_nodelay` `10/16` | `curl_h2` `10/16` | `curl_h3` `10/16` | `dart_io` `64/64` | `curl_h2` `64/64` | `curl_h3` `64/64` |
|---|---:|---:|---:|---:|---:|---:|---:|
| **Low-RTT (~1.5 ms)** `cold_nolock` | 3,902 ms | 3,683 ms* (-6%) | 3,411 ms (-13%) | 3,319 ms (-15%) | 3,951 ms (+1%) | 3,228 ms (-17%) | 3,236 ms (-17%) |
| **Low-RTT (~1.5 ms)** `warm_304` | 504 ms | 515 ms* (+2%) | 487 ms (-3%) | 480 ms (-5%) | 559 ms (+11%) | 497 ms (-1%) | 494 ms (-2%) |
| **100 ms / 50M / 0% loss (BBR)** `cold_nolock` | 10,378 ms | 9,363 ms (-10%) | 9,602 ms (-7%) | 9,612 ms (-7%) | 9,190 ms (-11%) | 8,973 ms (-14%) | 8,648 ms (-17%) |
| **100 ms / 50M / 0% loss (BBR)** `warm_304` | 1,919 ms | 1,900 ms (-1%) | 1,895 ms (-1%) | 1,801 ms (-6%) | 1,040 ms (-46%) | 1,084 ms (-44%) | 900 ms (-53%) |
| **150 ms / 35M / 1% loss (BBR)** `cold_nolock` | 16,135 ms | 15,159 ms (-6%) | 14,375 ms (-11%) | 14,071 ms (-13%) | 13,267 ms (-18%) | 12,710 ms (-21%) | **12,200 ms (-24%)** |
| **150 ms / 35M / 1% loss (BBR)** `warm_304` | 2,721 ms | 2,720 ms (0%) | 2,930 ms (+8%) | 2,581 ms (-5%) | 1,955 ms (-28%) | 1,417 ms (-48%) | **1,181 ms (-57%)** |
| **150 ms / 35M / 1% loss (BBR)** `warm_200` | 3,113 ms | 3,705 ms (+19%) | 3,641 ms (+17%) | 3,075 ms (-1%) | 2,001 ms (-36%) | 2,166 ms (-30%) | **1,785 ms (-43%)** |
| **150 ms / 35M / 1% loss (CUBIC)** `cold_nolock` | 60,041 ms | 156,770 ms (+161%) | 151,367 ms (+152%) | **14,396 ms (-76%)** | — | — | — |

*\*Low-RTT baseline ran `http2_tuned` (before `http2_nodelay` was split out for the high-RTT profiles). Percentages in this table are relative to stock `dart_io 10/16`.*

---

## Methodology

### Workload

A standalone moderate-size Flutter application ([`sample_flutter_app/pubspec.yaml`](sample_flutter_app/pubspec.yaml)) resolving **134 packages** (129 hosted on `pub.dev` + 5 Flutter SDK packages; lockfile snapshot in [`sample_flutter_app/pubspec.lock`](sample_flutter_app/pubspec.lock)):

- **Cold download (`cold_nolock` / `cold_locked`):** **264 HTTP `200` requests** (version listings + package archives), **~38.7–38.9 MB** gzipped/wire, **~43.9–44.1 MB** decompressed, **~174 MB** unpacked on disk.
- **Warm ETag revalidation (`warm_304`):** `pub upgrade` with warm `PUB_CACHE` and `pubspec.lock` — **132 requests** (`304 Not Modified`, ~0 B body; occasional `200` if a package published between cache prep and run).
- **Warm packages, cold listing cache (`warm_200`):** `pub upgrade` with packages cached but `.cache/` deleted — **135 HTTP `200` requests**, **~639 KB** gzipped wire / **~5.90 MB** decompressed JSON.

### Harness & Environment

- **`pub` version:** Branched directly from [`dart-lang/pub`](https://github.com/dart-lang/pub) commit `a9ed06f7fb180b39b950aec878d4aa0911b7675e` (includes ETag conditional requests [`#4890`](https://github.com/dart-lang/pub/pull/4890); predates [`#4954`](https://github.com/dart-lang/pub/pull/4954)/[`#4955`](https://github.com/dart-lang/pub/pull/4955)), with minimal instrumentation in [`../../lib/src/`](../../lib/src/) (`bench_metrics.dart`, `entrypoint.dart`, `http.dart`, `source/hosted.dart`) and [`../../pubspec.yaml`](../../pubspec.yaml) to record `resolve_ms`/`download_ms`, pin `http2: 3.2.0`, and override `Pool(10)` / `Pool(16)` via env vars.
- **Compilation & runtime:** AOT-compiled (`dart compile exe`) using Dart `3.14.0-194.0.dev` on Linux x86_64 (48-core Xeon, kernel `7.1.6`), invoked with `--no-precompile` in a fresh process per trial.
- **Native libraries:** `libcurl 8.23.0`, `OpenSSL 3.6.5`, `nghttp2 1.70.0`, `ngtcp2 1.22.1`, `nghttp3 1.15.0`, `package:http2 3.2.0`.
- **Protocol & integrity checks:** Every run executes `pub`'s full CRC32C and SHA-256 verification and rotates client order across trials to cancel CDN/time drift. `libcurl` and `package:http2` record negotiated protocol, new connection counts, and compressed wire bytes; `dart:io` `HttpClient` does not expose per-response connection counts or compressed wire bytes (`connects=0`, `wire_bytes=0`, protocol fixed to `h1.1` since `dart:io` only speaks HTTP/1.1, and its concurrency ceiling is inferred from `pub`'s `Pool(16)`).
- **Dates collected:** 2026-11-19 UTC against live `pub.dev`.

### Degraded-Network Simulation (`tc netem`)

To evaluate realistic latency, bandwidth, packet loss, and congestion control against live `pub.dev` without root privileges, [`scripts/run_in_netem.sh`](scripts/run_in_netem.sh) and [`native/netns_relay.c`](native/netns_relay.c) build an unprivileged two-network-namespace topology (`unshare -Urm`):

```text
[ns_c: pub_bench.exe] <--- veth_c (MTU 1500, tc netem up) ---> [ns_s: relay sockets]
                      <--- veth_s (MTU 1500, tc netem down) ---        |
                                                       (SCM_RIGHTS fds)|
                                                                       v
                                                     [host netns: netns_relay] ---> pub.dev:443
```

- Hardware offloads (`gso`, `gro`, `tso`) are disabled on both `veth` ends so `tc netem` drops and delays real 1500-byte packets.
- **Important experimental note on TCP vs UDP/QUIC:** TCP connections are terminated at `netns_relay` so we can explicitly control the server-side congestion controller (`TCP_CONGESTION=bbr` to model Google Front End, or `cubic` to model CUBIC origins/proxies) over the shaped link. UDP packets pass through raw to `pub.dev:443`, so `curl_h3` runs end-to-end QUIC directly against Google Front End's BBR stack (including in the Profile 2B CUBIC comparison).

---

## Detailed Results

All numbers below are **medians in ms** with `(resolve / download)` breakdown and `%` change relative to `dart_io` in the same row. Raw trial-by-trial JSONL data lives in [`results/`](results/) and can be re-tabulated with `python3 scripts/summarize.py`.

### 1. Low-RTT Gigabit Baseline (~1.5 ms RTT, 5 interleaved trials/cell)

- Baseline RTT to `pub.dev`: `tcp ≈ 1.5 ms`, `tls ≈ 9.0 ms`, `ttfb ≈ 13.7 ms`.
- **Offline reference** (`pub get --offline`, no lockfile, 0 HTTP requests): **563 ms** (range `542–565 ms`; `545 ms` resolve / `6 ms` dl). Note that this runs a full solve without a lockfile, whereas `warm_304` and `warm_200` run `pub upgrade` with an existing lockfile.
- Raw data: [`results/fast_baseline.jsonl`](results/fast_baseline.jsonl) (215 runs, 0 errors).

#### Default `pub` pools (`listings=10`, `http=16`)

| Scenario | `dart_io` (h1.1) | `http2_default` (1 conn) | `http2_tuned` (1 conn) | `curl_h1` (10–16 conns) | `curl_h2` (1 conn) | `curl_h3` (1 conn) |
|---|---:|---:|---:|---:|---:|---:|
| **Cold, no lockfile** (264×`200`) | **3,902** (473 / 3,383) | **3,717** (-5%, 494 / 3,162) | **3,683** (-6%, 650 / 3,034) | **3,389** (-13%, 475 / 2,836) | **3,411** (-13%, 469 / 2,846) | **3,319** (-15%, 491 / 2,804) |
| **Cold, with lockfile** (264×`200`) | **3,868** (370 / 3,362) | **3,574** (-8%, 387 / 3,144) | **3,442** (-11%, 389 / 2,949) | **3,048** (-21%, 326 / 2,705) | **3,142** (-19%, 368 / 2,757) | **3,236** (-16%, 394 / 2,690) |
| **Warm, ETag `304`** (132×`304`) | **504** (486 / 6) | **498** (-1%, 478 / 8) | **515** (+2%, 496 / 8) | **500** (-1%, 476 / 6) | **487** (-3%, 466 / 8) | **480** (-5%, 461 / 7) |
| **Warm pkgs, cold `.cache/`** (135×`200`) | **563** (541 / 6) | **557** (-1%, 532 / 6) | **550** (-2%, 525 / 6) | **520** (-8%, 498 / 6) | **540** (-4%, 517 / 6) | **574** (+2%, 550 / 6) |

#### Lifted concurrency (`listings=64`, `http=64`)

| Scenario | `dart_io` (h1.1) | `http2_default` (1 conn) | `http2_tuned` (1 conn) | `curl_h1` (22–64 conns) | `curl_h2` (1 conn) | `curl_h3` (1–2 conns) |
|---|---:|---:|---:|---:|---:|---:|
| **Cold, no lockfile** (264×`200`) | **3,951** (529 / 3,400) | **3,713** (-6%, 487 / 3,200) | **3,561** (-10%, 478 / 3,055) | **3,298** (-17%, 468 / 2,806) | **3,228** (-18%, 441 / 2,744) | **3,236** (-18%, 451 / 2,768) |
| **Warm, ETag `304`** (128×`304` + 4×`200`) | **559** (540 / 6) | **542** (-3%, 526 / 6) | **532** (-5%, 516 / 6) | **490** (-12%, 469 / 6) | **497** (-11%, 478 / 6) | **494** (-12%, 475 / 6) |
| **Warm pkgs, cold `.cache/`** (135×`200`) | **604** (578 / 6) | **561** (-7%, 539 / 7) | **549** (-9%, 525 / 8) | **599** (-1%, 531 / 6) | **544** (-10%, 520 / 6) | **565** (-6%, 540 / 6) |

**Observations:**
- `curl_h1` is as fast as `curl_h2` on cold downloads (`3,389 / 3,048 ms` vs `3,411 / 3,142 ms`), proving the 13–21% speedup over `dart_io` on low-RTT links is **off-isolate C/OpenSSL I/O and decompression**, not HTTP/2 framing.
- At `64/64`, opening 22–33 parallel HTTP/1.1 connections regresses `warm_200` on `dart_io` (`604 ms`) and `curl_h1` (`599 ms`), whereas single-connection `curl_h2` stays at `544 ms` (-9% vs `curl_h1`).
- Warm cache (`~480–560 ms`) is dominated by single-isolate Dart CPU and local disk I/O (comparable to the `563 ms` offline no-lockfile solve), leaving little room for HTTP protocol differences at 1.5 ms RTT.

---

### 2. Profile 1: High-RTT Broadband (100 ms RTT · 50/20 Mbps · 0% loss · BBR)

`tc netem`: upstream `delay 50ms rate 20mbit limit 4000`, downstream `delay 50ms rate 50mbit limit 4000`. 3 interleaved trials/cell. Raw data: [`results/profile1_rtt100_50m_0loss.jsonl`](results/profile1_rtt100_50m_0loss.jsonl) (and [`results/probes_http2_diagnostics.jsonl`](results/probes_http2_diagnostics.jsonl) for the 1-trial `http2_default` cold timeout probe; `run_all_profiles.sh` omits that >120 s probe by default).

#### Default `pub` pools (`listings=10`, `http=16`)

| Scenario | `dart_io` (h1.1) | `http2_default` (1 conn) | `http2_tuned` (Nagle on) | `http2_nodelay` (1 conn) | `curl_h1` (10–16 conns) | `curl_h2` (1 conn) | `curl_h3` (1 conn) |
|---|---:|---:|---:|---:|---:|---:|---:|
| **Cold, no lockfile** (264×`200`) | **10,378** (2,010 / 8,246) | **>120s timeout** *(1 probe)* | **11,045** (+6%, 3,370 / 7,428) | **9,363** (**-10%**, 2,106 / 7,131) | **10,503** (+1%, 1,998 / 8,384) | **9,602** (-7%, 2,104 / 7,390) | **9,612** (-7%, 2,005 / 7,477) |
| **Warm, ETag `304`** (132×`304`) | **1,919** (1,895 / 6) | **3,020** (+57%, 2,998 / 6) | **3,242** (+69%, 3,223 / 6) | **1,900** (-1%, 1,880 / 6) | **1,903** (-1%, 1,883 / 6) | **1,895** (-1%, 1,875 / 6) | **1,801** (-6%, 1,775 / 7) |
| **Warm pkgs, cold `.cache/`** (135×`200`) | **2,170** (2,043 / 8) | **3,262** (+50%, 3,048 / 6) | — | **2,277** (+5%, 2,153 / 6) | **2,150** (-1%, 2,023 / 6) | **2,262** (+4%, 2,137 / 6) | **2,125** (-2%, 1,997 / 6) |

#### Lifted concurrency (`listings=64`, `http=64`)

| Scenario | `dart_io` (h1.1) | `http2_tuned` (Nagle on) | `http2_nodelay` (1 conn) | `curl_h1` (64 conns) | `curl_h2` (1 conn) | `curl_h3` (1–2 conns) |
|---|---:|---:|---:|---:|---:|---:|
| **Cold, no lockfile** (264×`200`) | **9,190** (1,104 / 7,971) | — | **8,428** (**-8%**, 1,259 / 7,048) | **9,323** (+1%, 1,212 / 7,987) | **8,973** (-2%, 1,261 / 7,538) | **8,648** (-6%, 1,177 / 7,359) |
| **Warm, ETag `304`** (132×`304`) | **1,040** *(max 1,920)* (1,020 / 6) | **1,086** (+4%, 1,067 / 6) | **1,068** (+3%, 1,048 / 6) | **950** (-9%, 929 / 6) | **1,084** (+4%, 1,065 / 6) | **900** (**-13%**, 877 / 6) |
| **Warm pkgs, cold `.cache/`** (135×`200`) | **1,340** (1,213 / 6) | — | **1,462** (+9%, 1,336 / 7) | **1,425** (+6%, 1,291 / 6) | **1,440** (+7%, 1,311 / 8) | **1,305** (-3%, 1,179 / 6) |

**Observations:**
- **Why `http2_tuned` regressed +69% on `warm_304`:** `SecureSocket.connect` leaves Nagle's algorithm enabled, whereas both `dart:io` `HttpClient` and `libcurl` set `TCP_NODELAY`. With `Pool(10)`, small `HEADERS` frames trigger Nagle + delayed-ACK stalls. Enabling `SocketOption.tcpNoDelay = true` (`http2_nodelay` vs `http2_tuned` in the clean 3-trial Profile 1 runs above) cut `warm_304` from **3,242 ms → 1,900 ms** and `cold_nolock` from **11,045 ms → 9,363 ms**.
- **Concurrency dominates protocol:** With `Pool(10)`, 132 version listings require ~13 sequential RTT waves (~1.9 s) regardless of HTTP/1.1 vs HTTP/2. Raising concurrency to `64/64` halves `warm_304` across all clients (~1.9 s → ~0.9–1.08 s).

---

### 3. Profile 2A: High-RTT Lossy Link (150 ms RTT · 35/10 Mbps · 1% RT loss · BBR)

`tc netem`: upstream `delay 75ms loss 0.5% rate 10mbit limit 4000`, downstream `delay 75ms loss 0.5% rate 35mbit limit 4000` (≈ 1% round-trip packet loss). 3 interleaved trials/cell. Raw data: [`results/profile2_rtt150_35m_1loss.jsonl`](results/profile2_rtt150_35m_1loss.jsonl).

#### Default `pub` pools (`listings=10`, `http=16`)

| Scenario | `dart_io` (h1.1) | `http2_nodelay` (1 conn) | `curl_h1` (10–16 conns) | `curl_h2` (1 conn) | `curl_h3` (1 conn) |
|---|---:|---:|---:|---:|---:|
| **Cold, no lockfile** (264×`200`) | **16,135** (2,893 / 13,070) | **15,159** (-6%, 3,155 / 11,827) | **16,156** (+0%, 3,017 / 12,966) | **14,375** (-11%, 3,511 / 10,543) | **14,071** (**-13%**, 2,910 / 10,981) |
| **Warm, ETag `304`** (131×`304` + 1×`200`) | **2,721** (2,703 / 6) | **2,720** (0%, 2,700 / 6) | **2,799** (+3%, 2,779 / 6) | **2,930** (+8%, 2,911 / 6) | **2,581** (-5%, 2,562 / 6) |
| **Warm pkgs, cold `.cache/`** (135×`200`) | **3,113** (2,938 / 6) | **3,705** (**+19%**, 3,530 / 6) | **3,131** (+1%, 2,954 / 8) | **3,641** (**+17%**, 3,458 / 6) | **3,075** (-1%, 2,898 / 6) |

#### Lifted concurrency (`listings=64`, `http=64`)

| Scenario | `dart_io` (h1.1) | `http2_nodelay` (1 conn) | `curl_h1` (64 conns) | `curl_h2` (1 conn) | `curl_h3` (1–2 conns) |
|---|---:|---:|---:|---:|---:|
| **Cold, no lockfile** (264×`200`) | **13,267** (2,178 / 11,033) | **14,000** (+6%, 1,916 / 11,840) | **14,765** (+11%, 2,231 / 12,258) | **12,710** (-4%, 2,078 / 10,462) | **12,200** (**-8%**, 1,595 / 10,390) |
| **Warm, ETag `304`** (131×`304` + 1×`200`) | **1,955** *(1,804–2,286)* (1,932 / 6) | **1,449** (**-26%**, 1,431 / 6) | **1,777** (-9%, 1,751 / 6) | **1,417** (**-28%**, 1,398 / 6) | **1,181** (**-40%**, 1,160 / 6) |
| **Warm pkgs, cold `.cache/`** (135×`200`) | **2,001** (1,819 / 6) | **2,112** (+6%, 1,936 / 6) | **2,148** (+7%, 1,969 / 7) | **2,166** (+8%, 1,989 / 7) | **1,785** (**-11%**, 1,611 / 6) |

**Observations:**
- **TCP head-of-line blocking is directly visible on `warm_200` (`10/16`):** both `http2_nodelay` (**3,705 ms**, +19%) and `curl_h2` (**3,641 ms**, +17%) lose badly to HTTP/1.1 (**3,113–3,131 ms**) and HTTP/3 (**3,075 ms**), because a single dropped packet stalls all 10 multiplexed multi-packet JSON responses on the lone TCP connection.
- **Handshake avoidance wins on `warm_304` (`64/64`):** 64 HTTP/1.1 connections at 1% loss almost guarantee handshake retransmits (`dart_io` **1,955 ms**, `curl_h1` **1,777 ms**), while single-connection HTTP/2 drops to **1,417–1,449 ms** (-26% to -28%) and HTTP/3 drops to **1,181 ms** (-40%, or **-57%** vs stock `dart_io 10/16`).

---

### 4. Profile 2B: Same Lossy Link with TCP CUBIC Origin (`cold_nolock`, `10/16`)

Same `tc netem` impairment (150 ms RTT, 35/10 Mbps, 1% RT loss), but `netns_relay` uses `TCP_CONGESTION=cubic` instead of `bbr`. 3 interleaved trials/cell. Raw data: [`results/profile2_rtt150_35m_1loss.jsonl`](results/profile2_rtt150_35m_1loss.jsonl).

| Client | Connections | Median (ms) | Range (ms) | vs `dart_io` |
|---|---:|---:|---:|---:|
| **`curl_h3`** *(end-to-end QUIC to GFE BBR)* | 1 | **14,396** | 13,936 – 14,422 | **-76% (4.2× faster)** |
| **`dart_io`** (h1.1, CUBIC) | up to 16 *(inferred)* | **60,041** | 50,652 – 68,059 | baseline |
| **`curl_h1`** (h1.1, CUBIC) | 16 | **65,293** | 62,996 – 74,795 | +9% |
| **`curl_h2`** (h2, CUBIC) | 1 | **151,367** | 132,168 – **>180,000 timeout** *(1/3)* | **+152% (2.5× slower)** |
| **`http2_nodelay`** (h2, CUBIC) | 1 | **156,770** | 145,069 – 161,790 | **+161% (2.6× slower)** |

With CUBIC, each packet loss slashes cwnd by 30% on a single TCP connection, capping throughput far below the link rate. HTTP/1.1 spreads loss across 16 independent TCP congestion windows (**2.5–2.6×** faster than single-connection HTTP/2 on `dart_io`, **2.3–2.4×** faster on `curl_h1`).

---

## Reproducing the Benchmarks

### Prerequisites

- **Dart SDK** (`>=3.10`, e.g., Dart 3.13/3.14) and a local **Flutter SDK** checkout (needed because `sample_flutter_app/pubspec.yaml` resolves `sdk: flutter` dependencies; set `FLUTTER_ROOT` or put `flutter` on `PATH`).
- **C compiler** (`gcc` or `clang`) and **`libcurl` development headers**:
  - On Debian/Ubuntu, `sudo apt install build-essential pkg-config libcurl4-openssl-dev python3` is enough for `curl_h1` and `curl_h2`.
  - **HTTP/3 (`curl_h3`)** requires `libcurl` built with `ngtcp2` and `nghttp3` (check `curl --version` for `HTTP3` in `Features:`). Most distro packages do not enable HTTP/3 yet, so reproducing `curl_h3` typically requires building `libcurl` from source with `--with-nghttp2 --with-ngtcp2 --with-nghttp3` (or using a newer distro release that ships HTTP/3-enabled `libcurl`).
- **For `tc netem` degraded-network profiles (Linux only):** `iproute2` (`ip`, `tc`), `ethtool`, `util-linux` (`unshare`, `nsenter`), unprivileged user namespaces enabled, and both `cubic` and `bbr` available in `/proc/sys/net/ipv4/tcp_available_congestion_control`.

### Build

```bash
git clone -b http-pub-benchmark --single-branch https://github.com/dart-lang/pub.git
cd pub/tool/http_pub_benchmark
./scripts/setup.sh
```

This runs `dart pub get` in the enclosing `pub` checkout, AOT-compiles [`pub_bench.dart`](pub_bench.dart) into `build/pub_bench.exe`, and builds `build/libpub_curl.so` and `build/netns_relay`.

### Run

Re-tabulate the checked-in results:

```bash
python3 scripts/summarize.py
```

Run a quick 1-trial smoke test on your direct network:

```bash
FLUTTER_ROOT=/path/to/flutter python3 scripts/run_bench.py \
  --profile smoke \
  --out build/smoke.jsonl --truncate \
  --trials 1 \
  --clients dart_io,http2_nodelay,curl_h1,curl_h2,curl_h3 \
  --matrix cold_nolock:10:16,warm_304:10:16
```

Run inside a simulated 150 ms RTT / 35 Mbps / 1% loss BBR link (Linux):

```bash
FLUTTER_ROOT=/path/to/flutter ./scripts/run_in_netem.sh \
  "delay 75ms loss 0.5% rate 10mbit limit 4000" \
  "delay 75ms loss 0.5% rate 35mbit limit 4000" \
  bbr -- python3 scripts/run_bench.py \
    --profile rtt150_35m_1loss \
    --out build/netem.jsonl --truncate \
    --trials 3 \
    --clients dart_io,http2_nodelay,curl_h1,curl_h2,curl_h3 \
    --matrix cold_nolock:10:16,warm_304:10:16,warm_304:64:64
```

Run the entire multi-profile suite:

```bash
FLUTTER_ROOT=/path/to/flutter ./scripts/run_all_profiles.sh
```

---

## Directory Layout

```text
tool/http_pub_benchmark/
├── pub_bench.dart                      # Entrypoint + dart:io, package:http2, and FFI libcurl clients
├── native/
│   ├── netns_relay.c                   # Unprivileged two-netns TCP (BBR/CUBIC) + UDP relay
│   └── pub_curl.c                      # FFI libcurl multi-handle worker thread (H1.1 / H2 / H3)
├── results/
│   ├── fast_baseline.jsonl             # 215 runs (~1.5 ms RTT, 5 trials/cell + offline reference)
│   ├── profile1_rtt100_50m_0loss.jsonl # 105 runs (100 ms RTT, 50/20 Mbps, 0% loss, BBR)
│   ├── profile2_rtt150_35m_1loss.jsonl # 105 runs (150 ms RTT, 35/10 Mbps, 1% loss, BBR + CUBIC)
│   └── probes_http2_diagnostics.jsonl  # 25 exploratory 1-trial probes (incl. 64 KiB window timeout)
├── sample_flutter_app/
│   ├── pubspec.yaml                    # Moderate Flutter app benchmark pubspec (134 resolved pkgs)
│   └── pubspec.lock                    # Reference lockfile from the Nov 2026 benchmark run
└── scripts/
    ├── run_all_profiles.sh             # Full reproduction driver across all profiles
    ├── run_bench.py                    # Configurable interleaved benchmark runner
    ├── run_in_netem.sh                 # Unprivileged Linux two-netns tc-netem wrapper
    ├── setup.sh                        # Compiles pub_bench.exe, libpub_curl.so, and netns_relay
    └── summarize.py                    # Regenerates markdown tables from results/*.jsonl
```

Plus [`../../lib/src/bench_metrics.dart`](../../lib/src/bench_metrics.dart) and minimal instrumentation in [`../../lib/src/entrypoint.dart`](../../lib/src/entrypoint.dart), [`../../lib/src/http.dart`](../../lib/src/http.dart), [`../../lib/src/source/hosted.dart`](../../lib/src/source/hosted.dart), and [`../../pubspec.yaml`](../../pubspec.yaml).
