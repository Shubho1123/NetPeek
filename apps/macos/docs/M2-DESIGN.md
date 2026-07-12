# NetPeek M2 — Dashboard & History: Technical Design

Status: **draft for review — no code until approved**
Last updated: 2026-07-11 · Builds on v0.1.0-m1

## 1. Goals & non-goals

**Goals**: a premium native dashboard window; 24h/7d/30d history backed by
SQLite; search/filter; interface selection (Wi-Fi/Ethernet/VPN); daily/
weekly/monthly stats; export; a **live connection inspector**. Hold the M1
budgets (RAM < 20 MB, idle CPU < 0.5%) and architecture (Swift 6, SwiftUI,
Observation, actors; `NetPeekCore` UI-independent; native frameworks only).

**Non-goals (M2)**: per-host *history* (live-only in the inspector — §6);
blocking (post-v1); iCloud/sync.

## 2. Dashboard window architecture

- A single `Window("NetPeek", id: "dashboard")` scene, opened from the menu
  bar dropdown ("Open Dashboard…") via `@Environment(\.openWindow)`.
- **Activation policy**: the app stays a menu bar agent (`.accessory`) by
  default. While a dashboard window is open, switch to `.regular` (Dock icon,
  Cmd-Tab, full menu bar) via `NSApplication.setActivationPolicy`; revert to
  `.accessory` when the last window closes. This keeps the lightweight
  always-on feel while giving the dashboard first-class window behavior.
- **Layout**: `NavigationSplitView` — a `.sidebar`-material source list
  (Overview · Apps · Connections · History) and a detail pane per section.
  Charts use **Swift Charts** (`import Charts`, a native framework — no
  dependency). Materials (`.regularMaterial`/`.thinMaterial`), SF Symbols,
  `.monospacedDigit()`, and the existing `Theme` tokens carry the M1 look
  up to window scale.
- **Sections**:
  - *Overview*: current throughput, today's totals, a 24h area chart,
    top apps today.
  - *Apps*: searchable/sortable table (Swift `Table`) of apps with
    today/period usage; selecting one shows its history + live connections.
  - *Connections*: the live connection inspector (§6), global or per-app.
  - *History*: range switch (24h/7d/30d), interface filter, per-interface and
    per-app breakdowns, daily/weekly/monthly aggregates, export.

## 3. Core data-model additions (all in NetPeekCore, UI-independent)

```swift
// Live per-connection detail for the inspector (§6).
struct ConnectionDetail: Sendable, Identifiable {
    let id: UInt64                 // ntstat srcref
    let pid: pid_t
    let transport: TransportProtocol      // tcp / udp
    let remoteAddress: String
    var remoteHostname: String?           // filled async by HostResolver
    let remotePort: UInt16
    let localPort: UInt16
    var tcpState: String?                 // ESTABLISHED, etc. (tcp only)
    var rxBytes: UInt64, txBytes: UInt64  // cumulative
    var rxRate: Double, txRate: Double     // bytes/sec
}

// History rollups returned by HistoryStore queries.
struct UsageBucket: Sendable { let start: Date; let rxBytes: UInt64; let txBytes: UInt64 }
struct AppUsage: Sendable { let identity: AppIdentity; let rxBytes: UInt64; let txBytes: UInt64 }
struct AppIdentity: Sendable, Hashable { let executable: String; let bundleID: String?; let displayName: String }
```

## 4. SQLite schema & storage strategy

- **Engine**: the OS-provided `libsqlite3` via Swift's `import SQLite3` — no
  third-party wrapper, consistent with "native only." Single-file DB in
  `~/Library/Application Support/NetPeek/history.sqlite`, **WAL** mode.
- **Granularity**: 1-minute buckets (`bucket` = unix epoch ÷ 60). A bucket
  stores **bytes transferred during that minute** (delta of cumulative
  counters), not a rate — so day/week/month totals are exact sums.

```sql
CREATE TABLE app (
  id           INTEGER PRIMARY KEY,
  executable   TEXT NOT NULL UNIQUE,   -- stable identity across pid reuse
  bundle_id    TEXT,
  display_name TEXT NOT NULL
);
CREATE TABLE sample_interface (        -- system + per-interface throughput
  bucket    INTEGER NOT NULL,
  interface TEXT    NOT NULL,          -- "en0", "utun3", …
  rx_bytes  INTEGER NOT NULL,
  tx_bytes  INTEGER NOT NULL,
  PRIMARY KEY (bucket, interface)
);
CREATE TABLE sample_app (              -- per-app throughput
  bucket   INTEGER NOT NULL,
  app_id   INTEGER NOT NULL REFERENCES app(id),
  rx_bytes INTEGER NOT NULL,
  tx_bytes INTEGER NOT NULL,
  PRIMARY KEY (bucket, app_id)
);
CREATE INDEX idx_app_bucket ON sample_app(app_id, bucket);
```

- **Size**: interface ≈ (active interfaces)×1440/day; app ≈ (active apps with
  traffic)×1440/day. Rows are tiny; 30 days is low single-digit MB. A daily
  `prune` deletes rows older than the retention setting; `VACUUM` occasionally.
- **Writer**: a `HistoryStore` **actor** owns the sole connection; all writes
  go through it. Buckets are flushed **once per minute** in a single
  transaction (batched inserts), never per tick — protects disk & wakeups.
- **Interface attribution caveat**: ntstat flows don't map cleanly to a
  physical interface, so `sample_app` is interface-agnostic. Interface
  selection (§7) filters the **system/interface** view; the per-app view is
  all-interfaces. (Flagged in §11 to confirm.)

## 5. Continuous history recording & cadence (the key tension)

Per-app history must accrue **even when no UI is visible** — but M1 gates the
expensive per-flow query behind dropdown visibility. Resolution: split
cadence by *purpose*, not just visibility.

| Loop | Cadence | Runs when | Cost |
|---|---|---|---|
| Menu bar rate | 1 s | always | 1 `sysctl` (unchanged from M1) |
| History accrual (per-app) | **10 s** | always | 1 `QUERY_SRC(ALL)` + new-flow descs |
| Live detail (dropdown/dashboard) | 1 s | while visible | full per-flow path |

A `HistoryRecorder` actor pulls cumulative per-app/per-interface counts on the
10 s history loop, accumulates minute deltas, and hands complete buckets to
`HistoryStore` at each minute rollover. Because buckets store **byte totals**,
a 10 s sample interval loses no accuracy for per-minute sums. When a detailed
UI is visible the 1 s samples feed the same accumulator (finer, still exact).

Budget note: +6 lightweight `QUERY_SRC(ALL)` per minute at idle. Expected well
under the 0.5% CPU budget; **measured and reported before M2 sign-off** (a
named risk, not an assumption).

## 6. Live connection inspector (the standout feature)

Expanding an app shows a live table of its connections, each with: remote
IP → hostname, port, protocol, TCP state, bytes sent/received, and live
rate. Built entirely on data we already collect plus two additions:

- **Source**: ntstat per-flow — remote endpoint (pinned in M1.5, offset 168),
  cumulative bytes, and rate (delta) are in hand. **Protocol** comes from the
  provider id (TCP kernel/userland vs UDP). **TCP state** is the one new
  field: either pin the state offset in the ntstat descriptor, or correlate a
  flow to `ConnectionEnumerator`'s libproc socket info by (localPort,
  remotePort) — the enumerator already returns `tcpsi_state`. Plan: try the
  descriptor offset first (one parse, no extra syscalls); fall back to
  libproc correlation. Pinned empirically with a live test, as before.
- **Reverse DNS**: a `HostResolver` actor — async `getnameinfo` off the main
  actor, LRU-cached, resolving IP → hostname lazily for *visible* rows only
  (never blocks sampling or UI). IP shows immediately; hostname fills in.
  This is the same resolver M3 will reuse for the dropdown's per-host rows.
- **Gating**: the inspector's 1 s per-flow detail runs only while its view is
  visible (same pattern as the dropdown), so it costs nothing when unseen.

`FlowMonitor` gains `connections(for pid: pid_t?) -> [ConnectionDetail]`
(nil pid = all), built from its existing srcref → (descriptor, counts) maps.

## 7. Interface selection

`InterfaceSampler` already yields per-interface counters and loopback flags.
Classify each interface (Wi-Fi / Ethernet / VPN / other) by name prefix and
`SCNetworkInterface` type where available (`en*` Wi-Fi/Ethernet disambiguated
via SystemConfiguration; `utun*/ipsec*/ppp*` → VPN). The Overview/History
system charts filter by a chosen interface or "All". Persisted per-interface
history (`sample_interface`) makes historical interface filtering exact.

## 8. Statistics, search & export

- **Aggregates**: daily/weekly/monthly totals via SQL `GROUP BY` over bucket
  ranges (system, per-interface, per-app). "Top apps this week", peak
  minute, busiest hour, etc.
- **Search/filter**: Apps table filters by name substring; History filters by
  interface + range. All server-side (SQL) to stay light.
- **Export**: CSV (and JSON) of the selected range via a save panel —
  `HistoryStore.export(range:format:)` returns data; the app writes it. No
  network, user-initiated (respects the "downloading a file" gate — it's a
  local save the user triggers).

## 9. Performance strategy (do not regress M1)

- Menu bar path is **untouched** (still 1 `sysctl`/s, guarded assigns).
- History writes batched once/minute in a transaction; WAL; tiny page cache.
- Dashboard queries are **async, cached, and event-driven** — charts render
  from an in-memory result set, re-queried only on range/filter change or a
  new minute bucket, never every tick.
- All detailed/live sampling stays visibility-gated.
- DB bounded by retention pruning; `HistoryStore` is the only writer.
- Re-run the full benchmark suite (§7.2 of DESIGN.md) after M2; the always-on
  10 s history loop is the one new idle cost to certify.

## 10. Testing (NetPeekCore stays fully testable)

- `HistoryStore`: in-memory (`:memory:`) SQLite DB — insert/query/prune/
  aggregate/export unit tests; bucket math; retention.
- `HistoryRecorder`: pure accumulation of deltas into minute buckets
  (injected clock) — unit tested without I/O.
- `ConnectionDetail` assembly + TCP-state resolution: live test generating a
  known loopback connection, asserting protocol/state/endpoint.
- `HostResolver`: resolves a known IP (e.g. 127.0.0.1 → localhost) and caches.
- Interface classification: unit test over sample interface names.

## 11. Open decisions to confirm before coding

1. **Per-host history**: keep it live-only for M2 (inspector), DB stores
   system+interface+app only? (Bounds DB; per-host history can come later.)
2. **Per-app × interface**: accept that per-app history is interface-agnostic
   (ntstat can't cheaply attribute a flow to an interface)? Interface
   filtering then applies to the system/interface view only.
3. **Reverse DNS now**: pull `HostResolver` into M2 for the inspector (vs.
   deferring all DNS to M3)? Recommended — the inspector needs hostnames.
4. **Retention default & prune cadence**: 24h default (per M1 settings),
   prune hourly + on launch — OK?
5. **Export formats**: CSV + JSON enough for M2?

## 12. Proposed M2 build order (each step demoable + benchmarked)

- **M2.1** `HistoryStore` actor + schema + tests (no UI).
- **M2.2** `HistoryRecorder` + always-on 10 s accrual; verify idle budget.
- **M2.3** Dashboard window shell (NavigationSplitView, activation policy,
  Overview with live + 24h chart).
- **M2.4** Apps section (Table, search, per-app history) + interface selection.
- **M2.5** Live connection inspector (`FlowMonitor.connections`, TCP state,
  `HostResolver`).
- **M2.6** History section: 7d/30d, daily/weekly/monthly, export.
- **M2.7** Polish + full benchmark + docs + `v0.2.0-m2` checkpoint.
```
