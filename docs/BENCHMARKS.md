# NetPeek Benchmarks

Per-milestone performance measurements against the budgets in DESIGN.md §7:
RAM < 20 MB · idle CPU < 0.5% · minimal wakeups · startup < 500 ms.

Measurement protocol is DESIGN.md §7.2. Record idle (UI closed) and active
(window open, live traffic) for each. Same machine each run.

Machine: Apple Silicon · macOS 26 · Command Line Tools (Swift 6.3.3).

## M0 — Data-source validation (library only, no app)

No app process yet, so RAM/CPU/wakeups/startup budgets don't apply — those
begin at M1 when there's a running `MenuBarExtra`. What M0 establishes is
that the *chosen mechanism* is budget-friendly by construction:

- **Flow data is push-based** (ntstat SRC_ADDED/REMOVED stream) → no polling
  timer for connection lifecycle.
- **Counts pulled in one `QUERY_SRC(ALL)` per tick** → O(1) syscalls per UI
  update regardless of flow count, not O(flows).
- **System-wide rate is one `sysctl` per tick.**

Test-suite runtime (proxy for API responsiveness, not a product metric):
full `NetPeekCore` suite incl. live kernel validation — **0.40 s**, 12 tests.

| Metric | Budget | M0 | Notes |
|---|---|---|---|
| RAM | < 20 MB | n/a | no app process yet |
| Idle CPU | < 0.5% | n/a | measured from M1 |
| Wakeups | minimal | n/a | design is event-driven; measured from M1 |
| Startup | < 500 ms | n/a | measured from M1 |

## M1 — Menu bar MVP (2026-07-11)

Xcode 26.6, Release build, Apple Silicon. App is a menu-bar agent
(LSUIElement); measured while running idle (dropdown closed — the always-on
state), which is the budget-relevant condition.

| Metric | Budget | M1 (Release) | How measured |
|---|---|---|---|
| Physical footprint | < 20 MB | **14 MB** | `footprint <pid>` / `vmmap --summary` |
| Idle CPU | < 0.5% | **0.033%** | CPU-time delta (0.09→0.10 s) over 30 s idle |
| Wakeups | minimal | 1 Hz | single `Task.sleep` loop; one `sysctl` per tick while closed (verified 29 ticks/30 s) |
| Startup | < 500 ms | menu bar item immediate | app is alive and has the ntstat socket open within the first sample |

Notes:
- **Debug build**: 14.7 MB footprint, same ~0.03% idle CPU — budgets hold in
  both configs.
- **Functional proof of monitoring**: `lsof` shows the app holding an open
  `com.apple.network.statistics` control socket (the ntstat connection from
  `FlowMonitor.start()`); no crashes, clean log.
- The **full per-process path** (dropdown open) is the heavier one — one
  `QUERY_SRC(ALL)` + one `GET_SRC_DESC(ALL)` per tick, O(flows) — but runs
  only while the dropdown is on screen (`FlowMonitor` gates it via
  `sample()` vs. `sampleSystemRate()`). It is exercised end-to-end by
  `FlowMonitorLiveTests`.

### Perf bug caught and fixed during M1
`InterfaceSampler` resolved interface names with `if_indextoname`, whose
macOS implementation runs a full `getifaddrs()` per call — O(N²) syscalls
per sample. Switched to reading the name from the `sockaddr_dl` already in
the routing dump: **1000 snapshots went from a syscall storm to 29 ms
(~29 µs each)**, now locked by a regression test. (Separately, a units bug
in an early CPU-measurement script mis-parsed `M:SS.ss` as `MM:SS`, briefly
showing a phantom 4% — the real figure is 0.033%.)

## M1.5 — Polish pass (2026-07-11)

Release build, idle (dropdown closed), same machine. Adds: Preferences,
units, real icons, expandable per-host rows, smoothed graph, stats footer.

| Metric | Budget | M1.5 (Release) | Note |
|---|---|---|---|
| Physical footprint | < 20 MB | **16 MB** | +2 MB vs M1 for the richer UI + icon cache |
| Idle CPU | < 0.5% | **~0.36%** | menu bar redraws as live rates change; ~0.09 CPU-s / 25 s |
| Full-path footprint | < 20 MB | **16 MB** | with dropdown open + active download |

Budget-shaping intact: self-stats (`proc_pid_rusage`) and the per-flow query
run only while the dropdown is open; idle assigns to the published rates are
guarded so a quiet app does no menu bar redraws. Also added per-host
attribution (remote IPs parsed from the ntstat descriptor, offset 168) —
prepares M3's domain/service layer. 31 NetPeekCore tests pass.

## M2.1 / M2.2 — History storage + always-on recording (2026-07-11)

Release build, idle (no window), same machine. Adds SQLite history
(`HistoryStore`) and continuous recording (`HistoryRecorder` + a 10 s
always-on per-app sampling cadence, interface deltas every tick).

| Metric | Budget | M2.2 (Release) | Note |
|---|---|---|---|
| Physical footprint | < 20 MB | **16 MB** | unchanged from M1.5 |
| Idle CPU | < 0.5% | **0.40%** | +0.04 vs M1.5 — the approved always-on per-app history loop (0.16 CPU-s / 40 s) |
| Wakeups | minimal | 1 Hz | history piggybacks the menu bar loop (every 10th tick); no extra timers |

Accuracy: interface (system) history is exact — verified against a real
download (104 MB recorded vs ~100 MB transferred). Per-app history is
best-effort: a flow that lives entirely within one 10 s idle interval (a
short burst) can be missed, since a delta needs the flow present in two
consecutive samples; long-lived flows (streaming, downloads, syncing —
the common case) are captured. System totals stay exact regardless.

## M2.3 / M2.4 — Dashboard shell + Applications (2026-07-11)

Release build, same machine. The <20 MB / <0.5% budget applies to the
always-running **background/idle** state (menu bar agent, dashboard closed).

| State | Footprint | CPU | Note |
|---|---|---|---|
| Idle (dashboard closed) | **16 MB** | **0.33%** | within budget; shell adds no idle cost |
| Dashboard open (active) | ~90 MB | ~1.4% | rich native window: Table + charts + app icons + 1 Hz live updates; **stable, no leak** (88–92 MB over time) |

The open-window cost is the expected footprint of a native SwiftUI window
(comparable to Activity Monitor / Little Snitch when their windows are open);
it is freed when the window closes (dashboard-only state is cleared on close).
Window state restoration re-opens the dashboard on launch if it was open at
quit — verified the app returns to 16 MB idle once closed.

44 NetPeekCore tests. New Core infra: `FlowMonitor.connections()`
(per-flow ConnectionDetail: transport, ports, bytes, rate), `HostResolver`
(async reverse DNS, LRU, negatives cached).

## v0.2.0-beta — Connections + History + packaging (2026-07-11)

Release build. Full dashboard: Overview, Applications, Connections
(live TCP-state via public libproc), History (24h Swift Chart + today).

| State | Footprint | CPU | Note |
|---|---|---|---|
| Idle (dashboard closed) | **16 MB** | **0.44%** | within budget (90 s window; shorter windows read ±0.1% from noise) |
| Dashboard open (active) | ~90 MB | ~1.4% | rich native window; stable, no leak |

- **Memory card verified**: `SelfStats.ri_phys_footprint` matched the
  `footprint` tool exactly (30.6 MB vs 31 MB for a controlled test process).
- Deprecated `init(cString:)` fixed; clean Release build, 44 tests.
- Ships as an ad-hoc-signed DMG (`Scripts/make-dmg.sh`); not notarized
  (Gatekeeper right-click-Open on first launch).

## M2 (remainder) / M3

_Deferred to post-beta, after real-world usage: 7-day/30-day analytics,
export, reverse-DNS domains/services, WHOIS/ASN/country, notifications,
blocking._
