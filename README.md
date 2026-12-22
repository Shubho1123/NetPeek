# NetPeek

A lightweight macOS network traffic monitor — a menu bar item for live
bandwidth, backed by a full window for per-process, per-host, and historical
detail. Native Swift 6 / SwiftUI, no third-party dependencies.

**[Download the latest version](https://github.com/Shubho1123/NetPeek/releases/latest/download/NetPeek.dmg)** ·
[Website](https://netpeek.netlify.app) · macOS 14 or later, Apple silicon and Intel

See [docs/DESIGN.md](docs/DESIGN.md) for the plan,
[docs/M0-FINDINGS.md](docs/M0-FINDINGS.md) for the kernel-interface findings,
and [docs/BENCHMARKS.md](docs/BENCHMARKS.md) for measured performance.

## Features

- **Menu bar** — live speed, and a pop-up with the apps using the internet now.
- **Applications, Connections, History** — every app and connection, past days
  and months, per-app limits, a data plan forecast and a monthly report.
- **World Map** (opt-in) — where your data travels, along the main undersea
  cables. Routes are estimates.
- **Speed Boost and Browser** — a download queue that can use several
  connections at once, pauses and resumes, and a built-in browser that feeds it.
- **Diagnostics** — a step-by-step check, speed test and Wi-Fi signal.
- **Devices** — who is on your Wi-Fi. Router controls (block a device, Wi-Fi
  settings) work with some TP-Link routers, such as the Archer C50.
- **Data Saver & Focus** — warns about, or quits, apps that use data. It does
  not block traffic.

## Installing

1. Open **NetPeek.dmg** and drag **NetPeek** to **Applications**.
2. NetPeek is **not notarized** (that needs a paid Apple Developer account), so
   macOS warns on first launch. Open it once, click **Done**, then go to
   **System Settings › Privacy & Security** and click **Open Anyway**.
   On macOS 14 you can instead right-click NetPeek and choose **Open**.
3. Look for your speed in the menu bar. Later updates come from inside the app.

To build the DMG yourself: `bash Scripts/make-dmg.sh`.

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
