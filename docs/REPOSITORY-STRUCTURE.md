# Repository structure

NetPeek is organized to support **independent, fully native applications per
platform** that share a product identity (branding, docs, release process)
without sharing UI code or forcing a lowest-common-denominator architecture.

```
NetPeek/
├── apps/
│   ├── macos/            Native SwiftUI app (Swift 6, macOS 14+). Shipping.
│   └── windows/           Native WinUI 3 app (C#, MVVM). Roadmap only — not started.
├── shared/
│   ├── branding/          Logos, icons, colors, typography — source assets, not code.
│   ├── documentation/     User-facing help content shared across platforms (future).
│   ├── screenshots/       Marketing/store screenshots (future).
│   ├── release-notes/     Human-written per-release notes, feeding GitHub Releases (future).
│   └── appcast/           Sparkle's appcast.xml and any mirrored Windows feed.
├── website/               Reserved; empty until the site is built.
├── releases/              Local staging mirror of GitHub Releases (binaries gitignored).
└── docs/                  Repo-wide, cross-platform documentation (this file, the
                            Windows roadmap pointer, auto-update strategy, release
                            process, website strategy).
```

## Why `NetPeekCore` (the Swift package) lives under `apps/macos/`, not `shared/`

It's tempting to read "Core" as "shared business logic," but `NetPeekCore`
is built entirely on Darwin-specific APIs — the private `ntstat` kernel
socket, `libproc`, BSD sockets, `SQLite3` via the OS `libsqlite3` — none of
which exist on Windows. A future Windows app will need its own
data-collection layer built on Windows' own APIs (see
[../apps/windows/README.md](../apps/windows/README.md) for the leading
candidates). There is no meaningful code to share between a Swift/Darwin
core and a C#/Win32 core, so `NetPeekCore` stays scoped to
`apps/macos/Packages/NetPeekCore` where it belongs, and "shared" is reserved
for things that are *actually* platform-agnostic: brand assets, docs,
screenshots, release notes, and the update-feed hosting location.

## Where each platform's engineering docs live

Implementation-specific engineering documentation (e.g. the macOS app's
design doc, its kernel-interface findings, its benchmark history) lives
**inside that platform's `apps/<platform>/docs/`** — it documents that one
app's internals, not the product as a whole. This top-level `docs/` folder
is reserved for documentation that spans or precedes both platforms.

## What moved in this reorg (from the pre-cross-platform layout)

| Was | Now |
|---|---|
| `NetPeek.xcodeproj` | `apps/macos/NetPeek.xcodeproj` |
| `NetPeek/*.swift` | `apps/macos/Sources/*.swift` |
| `NetPeek/Assets.xcassets` | `apps/macos/Assets.xcassets` |
| `NetPeek/NetPeek.entitlements` | `apps/macos/Resources/NetPeek.entitlements` |
| `Packages/NetPeekCore` | `apps/macos/Packages/NetPeekCore` |
| `Scripts/make-dmg.sh` | `apps/macos/Scripts/make-dmg.sh` |
| `docs/DESIGN.md`, `M0-FINDINGS.md`, `M2-DESIGN.md`, `BENCHMARKS.md` | `apps/macos/docs/` |
| `logos/*.png` | `shared/branding/logos/` |

No source code changed as part of this move — only file locations, the
Xcode project's group structure (`NetPeek` group renamed to `Sources`, with
`Resources` and `Assets.xcassets` split out as siblings, matching the new
physical layout), and path references in scripts/docs. The app was rebuilt
and its full test suite re-run from the new location to confirm nothing
broke.
