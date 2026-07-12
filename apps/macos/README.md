# NetPeek for macOS

A lightweight macOS network traffic monitor — a menu bar item for live
bandwidth, backed by a full dashboard window for per-process, per-host, and
historical detail. Native Swift 6 / SwiftUI, no third-party dependencies.

**Status: v0.2.0-beta** — the first usable beta. See
[docs/DESIGN.md](docs/DESIGN.md) for the plan,
[docs/M0-FINDINGS.md](docs/M0-FINDINGS.md) for the kernel-interface findings,
and [docs/BENCHMARKS.md](docs/BENCHMARKS.md) for measured performance.

This is the macOS app specifically. For the product overview and the
cross-platform roadmap (including Windows), see the
[repository root README](../../README.md).

## Features

**Menu bar** — live download/upload rates (compact or detailed), and a
dropdown with big totals, a smoothed 60-second throughput graph, the top
network-using apps (real icons, expandable to peer hosts), and a self-stats
footer (RAM, CPU, peak ↓/↑).

**Dashboard** (click the window icon in the dropdown) — a native, resizable
window with a sidebar:
- **Overview** — current & peak rates, today's usage, active interface,
  active connections, NetPeek's own RAM/CPU, and a live throughput chart.
- **Applications** — a sortable, searchable table of apps (download, upload,
  total, last activity), each row expandable to its live connections
  (hostname, IP, port, protocol, speed, bytes).
- **Connections** — a live inspector of every flow: app, host, IP, port,
  protocol, TCP state, up/down, total, and duration.
- **History** — today's usage and a 24-hour throughput chart.
- **Settings** — launch at login, update interval, units (Bytes/Bits/Mbps),
  compact/detailed menu bar, show inactive apps, history retention, and the
  per-app history sampling cadence.

## Installing the beta

1. Open the DMG (see [releases/](../../releases/)) and drag **NetPeek.app**
   to **Applications**.
2. NetPeek is signed to run locally but **not notarized** (no Apple Developer
   account yet), so on first launch macOS Gatekeeper will warn about an
   "unidentified developer." To allow it: **right-click NetPeek in
   Applications → Open → Open**. You only need to do this once.
   - If it was blocked from a download, you can also clear the quarantine:
     `xattr -dr com.apple.quarantine /Applications/NetPeek.app`
3. NetPeek runs in the **menu bar** (no Dock icon). Look for the live ↓/↑
   rates; click them for the dropdown, and the window icon to open the
   dashboard.

No special permissions or admin rights are required — NetPeek reads network
statistics through a public/kernel interface that needs no entitlement.

To build the DMG yourself: `bash Scripts/make-dmg.sh` (run from this
directory; the output lands in `../../releases/macOS/v<version>/`).

## Layout

- `Packages/NetPeekCore/` — UI-independent core (sampling, aggregation,
  models, SQLite history) as a local Swift package. All logic lives and is
  unit-tested here.
- `Sources/` — the SwiftUI app target (menu bar agent + dashboard window).
- `Resources/` — `NetPeek.entitlements`.
- `Assets.xcassets/` — app icon, accent color.
- `Sparkle/` — reserved for future Sparkle 2 auto-update integration (not
  yet wired up).
- `NetPeek.xcodeproj` — app project; references `NetPeekCore` as a local
  Swift package.
- `docs/` — this app's design doc, kernel-interface findings, and
  per-milestone benchmarks.

## Building & running the app

```sh
# Open NetPeek.xcodeproj in Xcode and Run, or from the command line:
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
