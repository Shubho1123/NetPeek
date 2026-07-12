# NetPeek — Technical Design Document

Status: v1.1 — updated with owner feedback + M0 SDK findings
Last updated: 2026-07-11

## 1. Overview

NetPeek is a macOS network traffic monitor: a menu bar item for at-a-glance
bandwidth, backed by a full window for per-process, per-host, and historical
detail. v1 is a **polished observe-only monitor**; firewall/blocking work is
explicitly deferred until v1 is complete (§3.3).

### Goals (v1)
- Live system-wide upload/download rate in the menu bar with sparkline.
- Per-process bandwidth breakdown (which app, how much, right now).
- Per-connection detail: remote host/IP, port, protocol, state, per-app.
- **Per-host / per-domain / per-service attribution**: the data model must
  support answering "how much of Safari's traffic went to YouTube vs.
  GitHub vs. OpenAI" — flows are first-class, not just process totals (§6).
- Historical view: rate over time (last hour / 24h).
- **Strict performance budgets** (§7) — this is a monitoring tool; it must
  not itself be a resource problem.

### Goals (post-v1, out of scope for this doc's milestones)
- Block/limit specific apps or hosts (Little Snitch-style) via a
  `NetworkExtension` content filter. Deferred entirely until v1 ships
  polished. Will get its own design doc. The only v1 obligation: keep
  `NetPeekCore` and the data model shaped so the filter extension can slot
  in additively (§5).

### Non-goals
- Packet capture / payload inspection (Wireshark-class). NetPeek reports
  flow metadata and byte counts, not contents.
- VPN or DNS-proxy functionality; iOS; fleet/remote monitoring.

## 2. Constraints (owner-confirmed)

| Constraint | Decision |
|---|---|
| UI shape | Menu bar (always-on) + full window (detail) |
| Blocking | Post-v1 only; v1 is observe-only and polished |
| Frameworks | **Native Apple only.** Swift 6 (strict concurrency), SwiftUI, Observation, actors, async/await. No third-party dependencies — persistence via raw SQLite3 (libsqlite3 is OS-provided), not GRDB/Core Data. |
| Min OS | macOS 14+ |
| Performance | RAM < 20 MB, idle CPU < 0.5%, minimal wakeups (§7) |
| Prototyping | No throwaway prototypes — all spike code lands as reusable, tested code in the project (M0 output lives in `NetPeekCore`) |
| Testing | `NetPeekCore` fully UI-independent, covered by unit tests |
| Benchmarks | Memory, CPU, startup time, wakeups measured after **every** milestone (§7.2) |
| Distribution | Undecided; ntstat usage (§3.2) leans direct-distribution. Revisit at M4. |

## 3. API landscape — verified findings (M0, 2026-07-11)

Verified against the macOS 26 SDK headers on the development machine
(Command Line Tools, Swift 6.3.3), not assumed from memory.

### 3.1 What does NOT work (public per-process byte counters don't exist)

- **`proc_pid_rusage`** (`rusage_info_v0`–`v6`, `sys/resource.h`): CPU,
  energy, memory-footprint fields only. **No network byte counters at any
  struct version.** The original design's hope here is dead.
- **`PROC_PIDFDSOCKETINFO`** (`sys/proc_info.h`): `tcp_sockinfo` /
  `in_sockinfo` give local/remote address, port, protocol, TCP state —
  useful for connection *enumeration* — but `sockbuf_info` only exposes
  current buffer occupancy (`sbi_cc`), **not cumulative bytes**. Polling
  every fd of every process at 1 Hz would also blow the CPU budget.
- Conclusion: macOS has **no public API for per-process network byte
  counts**. Every tool that shows them (nettop, iStat Menus, Stats) uses
  the private interface below.

### 3.2 What DOES work

| Need | API | Status |
|---|---|---|
| System-wide ↑/↓ rate | `sysctl(NET_RT_IFLIST2)` → `if_msghdr2.ifm_data` (`if_data64`) | Public, 64-bit counters (no 4 GiB wrap like `getifaddrs`), verified in SDK |
| Connection enumeration per PID | `libproc`: `PROC_PIDLISTFDS` + `PROC_PIDFDSOCKETINFO` | Public, verified in SDK |
| **Per-flow bytes + PID attribution** | `com.apple.network.statistics` kernel control socket ("ntstat") | **Private.** Socket plumbing (`kern_control.h`, `sys_domain.h`, `CTLIOCGINFO`) is public; the message structs are not in the SDK and must be self-defined (from xnu source). No entitlement or root required. Event-driven: kernel pushes flow lifecycle + counts. |

**Why ntstat despite being private:**
1. It is the *only* source of per-process byte counts short of a
   NetworkExtension (which needs an Apple-granted entitlement and is
   deferred with the blocking work).
2. It is **per-flow**, which directly satisfies the per-host/per-domain
   requirement — each flow carries remote address + byte counts + owning
   PID. Process totals are just an aggregation.
3. It is **push-based** (kernel sends updates on a socket we can service
   with a single `DispatchSource`), which fits the wakeup budget far better
   than polling all PIDs.

**Risks and mitigations:**
- *Struct layout drift across macOS versions* (known history: header/
  message layouts changed several times in xnu). Mitigation: adaptive
  parsing keyed off message length + an M0 unit test that validates against
  live kernel behavior on the running OS; layout assumptions live in one
  file.
- *App Store review* would likely reject private-API usage. Acceptable:
  blocking (post-v1) forces direct distribution anyway. If App Store
  optionality is ever needed, `FlowSampler` is behind a protocol and an
  observe-only build can degrade to system-wide + connection enumeration.
- *Sandbox*: kernel control sockets are blocked in the App Sandbox — same
  distribution consequence, same mitigation.

### 3.3 Blocking (post-v1, noted for architecture only)

`NEFilterDataProvider` requires the `networkextension` content-filter
entitlement (Apple-granted, not self-service) and user approval of a system
extension. Nothing in v1 builds this, but: `NetPeekCore` models and the
XPC-friendly separation in §5 are designed so the filter lands additively.
The entitlement request should still be filed early (long Apple turnaround)
once distribution is decided at M4.

### 3.4 Supporting APIs (all public)

- **`MenuBarExtra`** (SwiftUI) for the menu bar surface.
- **Reverse DNS**: async `getnameinfo`/`Network.framework` off-main with an
  LRU cache; resolution is lazy (visible rows only) to protect budgets.
- **History**: OS-provided `libsqlite3` (native, no dependency), 1-minute
  buckets, WAL mode, single writer actor.
- **Launch at login**: `SMAppService`.

## 4. High-level architecture

```
┌────────────────────────────────────────────────────────────────┐
│ NetPeek.app (SwiftUI, macOS 14+, Swift 6 strict concurrency)   │
│                                                                 │
│  MenuBarExtra ─────────┐        Main Window ────────────────┐  │
│  │ rate + sparkline    │        │ process list (live)       │  │
│  │ top-5 processes     │        │ per-process → per-host    │  │
│  └──────────┬──────────┘        │ history charts            │  │
│             │                   └──────────────┬────────────┘  │
│             └──────────────┬────────────────────┘              │
│                            ▼  (@Observable view state)         │
│              ┌──────────────────────────────┐                  │
│              │ MonitorEngine (actor)        │  ← owns cadence, │
│              │  coalesces sampling, pauses  │    single timer   │
│              │  when nothing is visible     │                  │
│              └──────┬───────────┬───────────┘                  │
│                     ▼           ▼                              │
│   ┌──────────────────────────────────────────────┐            │
│   │ NetPeekCore (local SPM package — zero UI deps)│            │
│   │  Sampling/                                     │            │
│   │   InterfaceSampler   sysctl NET_RT_IFLIST2     │ public    │
│   │   FlowSampler        ntstat control socket     │ private   │
│   │   ConnectionEnumerator libproc                 │ public    │
│   │  Aggregation/                                  │            │
│   │   FlowTable          flow → process/host rollup│            │
│   │   ServiceCatalog     domain → service mapping  │            │
│   │  Resolution/HostResolver   async rDNS + LRU    │            │
│   │  History/HistoryStore      libsqlite3          │            │
│   │  Models/  Flow, ProcessUsage, HostUsage, ...   │            │
│   └──────────────────────────────────────────────┘            │
└────────────────────────────────────────────────────────────────┘
   (post-v1: NetPeekFilter system-extension target, XPC to app,
    depends only on NetPeekCore/Models — additive, not a rewrite)
```

Concurrency model: each sampler is an `actor` (or a non-Sendable type owned
by one). `FlowSampler` services the ntstat socket via a `DispatchSource`
read handler — **zero timers for flow data**; the kernel wakes us only when
there is something to report. `InterfaceSampler` is polled by
`MonitorEngine` on a single coalesced timer (with generous leeway) that
**suspends entirely** when neither the popover nor the window is visible and
the menu bar shows a static icon — the largest single lever on the idle-CPU
and wakeup budgets.

## 5. Project structure

```
NetPeek/
├── docs/
│   ├── DESIGN.md                  (this file)
│   └── BENCHMARKS.md              (per-milestone measurements, §7.2)
├── Packages/
│   └── NetPeekCore/               # M0 starts here — buildable/testable
│       ├── Package.swift          #   with CLT alone (swift test)
│       ├── Sources/
│       │   ├── CNetPeek/          # C shim: libproc/sysctl/kern_control
│       │   │   ├── include/CNetPeek.h   # + self-defined ntstat structs
│       │   │   └── shim.c
│       │   └── NetPeekCore/
│       │       ├── Sampling/      # InterfaceSampler, FlowSampler,
│       │       │                  #   NTStatClient, ConnectionEnumerator
│       │       ├── Aggregation/   # FlowTable, ServiceCatalog (M3)
│       │       ├── Resolution/    # HostResolver (M3)
│       │       ├── History/       # HistoryStore (M2)
│       │       └── Models/
│       └── Tests/NetPeekCoreTests/
├── NetPeek.xcodeproj              # created at M1 (requires full Xcode —
│   └── NetPeek/                   #   NOT currently installed; CLT only)
│       ├── NetPeekApp.swift       # @main: MenuBarExtra + WindowGroup
│       ├── MenuBar/  MainWindow/  Resources/
│       └── NetPeek.entitlements
└── README.md
```

Toolchain note: the dev machine currently has Command Line Tools only
(Swift 6.3.3, macOS 26 SDK). `NetPeekCore` builds and tests with `swift
test` today; **full Xcode must be installed before M1** (app target,
signing, `MenuBarExtra` previews).

## 6. Data model — flows are first-class

The per-host/per-domain requirement means byte counts attach to **flows**,
and process totals / host totals / service totals are all aggregations:

```swift
/// One kernel-reported flow (≈ one connection). Source: ntstat.
struct Flow: Sendable, Identifiable {
    let id: FlowID                  // kernel srcref (stable per flow)
    let pid: pid_t
    let transport: TransportProtocol       // tcp/udp
    let localPort: UInt16
    let remote: IPEndpoint                 // address + port
    var remoteHostname: String?            // filled async by HostResolver
    var rxBytes: UInt64, txBytes: UInt64   // cumulative, kernel-reported
    var lastUpdate: ContinuousClock.Instant
}

/// Rollups computed by FlowTable (pure functions — unit-testable):
struct ProcessUsage { pid, name, bundleID, rxRate, txRate, flows: [Flow] }
struct HostUsage    { hostname/ip, service: Service?, rxRate, txRate }
struct Service      { name: "YouTube" }   // via ServiceCatalog:
                                          // *.googlevideo.com|youtube.com → YouTube
                                          // *.github.com|githubusercontent.com → GitHub
                                          // *.openai.com|oaistatic.com → OpenAI …
struct RateSample   { timestamp, rxBytes, txBytes }   // history buckets
```

`ServiceCatalog` is a small, curated, updatable domain→service table
shipped as a resource (native `plist`/`json`, no dependency). Unmatched
domains fall back to registrable-domain grouping (`*.example.com` →
"example.com"). UI for this lands M3; the model exists from M0 so nothing
needs reshaping later.

## 7. Performance engineering

### 7.1 Budgets (hard requirements, owner-set)

| Metric | Budget | Primary design lever |
|---|---|---|
| RAM (footprint) | < 20 MB | No Electron-class caches; flow table capped with LRU eviction of dead flows; icons resolved lazily and cached small; SQLite WAL with tiny page cache |
| Idle CPU | < 0.5 % | Event-driven ntstat (no polling); interface poll timer suspended when no UI visible; timer leeway ≥ 30 % |
| Wakeups | Minimal (target: ≤ a few/sec active, ~0 idle) | Single coalesced timer; DispatchSource-driven socket reads; no per-row timers in UI; batched @Observable updates (≤ 1 UI publish/sec) |
| Startup | Menu bar item visible fast (target < 500 ms) | No blocking work before first frame; samplers start async after UI attaches |

### 7.2 Benchmark protocol — run after EVERY milestone

Recorded in `docs/BENCHMARKS.md` per milestone, same machine, same steps:

1. **Memory**: `footprint NetPeek` (or Activity Monitor "Memory" column)
   after 10 min idle + after 10 min of active monitoring with window open.
2. **CPU**: Activity Monitor % averaged over 5 min, idle (UI closed) and
   active; cross-check with `top -pid $(pgrep NetPeek) -stats cpu`.
3. **Wakeups**: `powermetrics --samplers tasks --show-process-energy -n 5`
   → idle wakeups/s for NetPeek, idle and active.
4. **Startup**: time from launch to menu bar item render (signpost +
   `xcrun xctrace` once Xcode is installed; `usleep`-free log timestamps
   until then).

A milestone is not "done" if it regresses a budget — fixing the regression
is part of the milestone.

## 8. Milestone plan

Every milestone ends demoable, benchmarked (§7.2), and with all spike code
living permanently in `NetPeekCore` with tests — no throwaway artifacts.

### M0 — Data-source validation as reusable code  ✅ COMPLETE (2026-07-11)
- Scaffolded `Packages/NetPeekCore` (SPM, Swift 6, strict concurrency, C shim
  target). Findings written up in `docs/M0-FINDINGS.md`.
- `InterfaceSampler` (`NET_RT_IFLIST2` 64-bit counters), `ConnectionEnumerator`
  (libproc), `NTStatClient` (ntstat control socket) — all implemented and
  covered by unit + live-kernel tests. **12/12 tests pass in 0.40 s.**
- Exit criteria **met**: ntstat proven viable, unprivileged, byte-accurate,
  with PID attribution, on macOS 26. Private wire layouts empirically pinned
  (three were wrong in the from-memory headers — see M0-FINDINGS). Direct
  distribution confirmed as the path (§3.3).
- Tests run via `Scripts/run-tests.sh` under CLT (see M0-FINDINGS toolchain
  note); plain `swift test` works once full Xcode is installed.

### M1 — Menu bar MVP  ✅ COMPLETE (2026-07-11)
- Hand-authored Xcode project (`NetPeek.xcodeproj`) with the app target and
  a local package reference to `NetPeekCore`; builds in Xcode 26.6 (Debug +
  Release), `xcodebuild` clean.
- Core aggregation layer added and tested: `FlowMonitor` (actor),
  `FlowAggregator` (pure rate math), `InterfaceRateMeter`, ntstat descriptor
  parsing (pid + process name, offsets pinned live). 26 tests pass.
- SwiftUI app: `MenuBarExtra` (window style) showing live ↓/↑ rates; dropdown
  with big Download/Upload readouts, a Canvas throughput **sparkline**, and
  the **top network-using apps** (icon + name + per-app rates), dark/light
  aware. Budget-aware sampling: cheap system-rate tick while closed, full
  per-flow enumeration only while the dropdown is open.
- **Benchmarks (Release): 14 MB footprint, 0.033% idle CPU** — both within
  budget (docs/BENCHMARKS.md). ntstat connection verified live via `lsof`.
- Perf bug found + fixed: `if_indextoname` O(N²) syscall storm → parse name
  from `sockaddr_dl` (regression-tested).

### M2 — Full window: process list + history
- Sortable live process table; `HistoryStore` (libsqlite3, 1-min buckets,
  24 h retention); history chart (Swift Charts). Exit: history survives
  relaunch; budgets hold with window open.

### M3 — Per-host/per-service detail + resolution
- Per-process flow drill-down; `HostResolver` (async rDNS, LRU, lazy);
  `ServiceCatalog` rollups (YouTube/GitHub/OpenAI-style grouping) in UI.
  Exit: select a process → live hosts/services with progressive hostname
  fill-in; no main-thread stalls; budgets hold.

### M4 — Polish + packaging
- Onboarding, preferences (launch at login, cadence, display format), app
  icon, distribution decision (§3.3), signing/notarization, file the
  NetworkExtension entitlement request for post-v1 blocking.
- Exit: installable notarized build; full benchmark table complete.

### (Post-v1) M5 — NetworkExtension flow filter + blocking
- Own design doc. Not scoped here beyond the architectural seams already
  reserved (§4, §5, §6).

## 9. Open questions (non-blocking)

1. History retention: 24 h assumed for v1 — say the word if you want
   weekly/monthly trends now (affects M2 schema, cheap to decide early).
2. Apple Developer Team ID for M4 signing — exists, or part of the work?
3. Menu bar UX anchor: closest to Stats / iStat Menus / Little Snitch mini
   monitor? (Affects M1 visual design only.)
