# NetPeek

A lightweight, native network traffic monitor — per-app bandwidth, live
connections, and history, without the resource footprint of an Electron app.

NetPeek is built as **independent, fully native applications per platform**
that share a product identity (branding, docs, release process) but never
share UI code or compromise a platform's own design language:

| Platform | Status | Stack |
|---|---|---|
| **macOS** | **v0.2.0-beta — shipping** | Swift 6, SwiftUI, native Apple frameworks only |
| **Windows** | Roadmap only — not started | WinUI 3, Windows App SDK, C#, MVVM |

- **macOS app**: [apps/macos/](apps/macos/) — see its
  [README](apps/macos/README.md) for features, install steps, and build
  instructions.
- **Windows app**: [apps/windows/](apps/windows/) — see its
  [README](apps/windows/README.md) for the full roadmap. Nothing is
  implemented yet; the folder exists so the eventual project has a home.

## Repository structure

See [docs/REPOSITORY-STRUCTURE.md](docs/REPOSITORY-STRUCTURE.md) for the
full layout and the reasoning behind it (in short: each platform's app —
including its "Core" business logic — lives under `apps/<platform>/`, since
neither Swift/Darwin nor C#/Win32 code is meaningfully shareable; `shared/`
holds things that genuinely are platform-agnostic, like brand assets and
release notes).

```
apps/        macos/ (shipping) and windows/ (roadmap) — independent native apps
shared/      branding, docs, screenshots, release notes, appcast hosting
website/     reserved, not yet built
releases/    local staging mirror of GitHub Releases
docs/        repo-wide docs: this structure, auto-update strategy,
             release process, website download strategy
```

## Cross-platform plans (not yet implemented)

- **Auto-update**: Sparkle 2 on macOS, Velopack on Windows — see
  [docs/AUTO-UPDATE.md](docs/AUTO-UPDATE.md) for the recommendation and why
  Velopack was chosen over Squirrel.Windows.
- **Releases**: each tagged version ships a macOS DMG and (once it exists) a
  Windows installer + portable ZIP from the same GitHub Release — see
  [docs/RELEASE-PROCESS.md](docs/RELEASE-PROCESS.md).
- **Website**: OS-detected download button with a manual override — see
  [docs/WEBSITE-STRATEGY.md](docs/WEBSITE-STRATEGY.md).

## Design principles (both platforms)

- Native frameworks only — no cross-platform UI toolkits, no shared
  rendering code between platforms.
- Each platform follows its own Human Interface Guidelines. A feature
  shipping on both platforms should feel like two different teams built it
  well, not one team's compromise.
- Strict performance discipline — see each platform's own docs for its
  specific budgets (the macOS app enforces < 20 MB RAM / < 0.5% idle CPU,
  measured every milestone).
