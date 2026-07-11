# NetPeek

A lightweight macOS network traffic monitor — a menu bar item for live
bandwidth, backed by a full window for per-process, per-host, and historical
detail. Native Swift 6 / SwiftUI, no third-party dependencies.

**Status:** early development. Milestones 0 (data-source validation) and 1
(menu bar MVP, plus a polish pass) are complete. See
[docs/DESIGN.md](docs/DESIGN.md) for the plan,
[docs/M0-FINDINGS.md](docs/M0-FINDINGS.md) for the kernel-interface findings,
and [docs/BENCHMARKS.md](docs/BENCHMARKS.md) for measured performance.

## Features (current)

- Live download/upload rates in the menu bar (compact or detailed).
- Dropdown with big Download/Upload totals, a smoothed 60-second throughput
  graph, and the top network-using apps with real icons.
- Per-app expansion to show remote hosts (peer IPs; reverse-DNS domains and
  services arrive in M3).
- Self-stats footer: RAM, CPU, peak download, peak upload.
- Preferences: launch at login, update interval (0.5–5 s), units
  (Bytes/Bits/Mbps), compact/detailed menu bar, show inactive apps, history
  retention.

## Layout

- `Packages/NetPeekCore/` — UI-independent core (sampling, aggregation,
  models) as a local Swift package. All logic lives and is unit-tested here.
- `NetPeek/` — the SwiftUI app target (menu bar agent).
- `NetPeek.xcodeproj` — app project; references NetPeekCore as a local package.
- `docs/` — design doc, findings, per-milestone benchmarks.

## Building & running the app

```sh
# Open in Xcode and Run, or from the command line:
xcodebuild -project NetPeek.xcodeproj -scheme NetPeek -configuration Release build
```

NetPeek is a menu-bar-only agent (no dock icon): after launch, look for the
live ↓/↑ rates in the menu bar and click them for the dropdown. Open
Preferences from the gear icon in the dropdown.

## Testing NetPeekCore

```sh
cd Packages/NetPeekCore
swift test                 # with Xcode installed
bash Scripts/run-tests.sh  # Command Line Tools fallback (no XCTest)
```

The live tests exercise the real kernel (generating loopback traffic and
reading it back through ntstat); they require no root and no entitlement.

## Design principles

- **Native Apple frameworks only** — Swift 6 strict concurrency, SwiftUI,
  Observation, actors, async/await. SQLite via the OS `libsqlite3`.
- **Strict performance budgets** — RAM < 20 MB, idle CPU < 0.5%, minimal
  wakeups; measured after every milestone in
  [docs/BENCHMARKS.md](docs/BENCHMARKS.md).
- **Observe first** — v1 is a polished monitor; firewall/blocking is a
  post-v1 milestone with its own design doc.
