# NetPeek for Windows — Roadmap

**Status: not started.** This document is the plan for a native Windows
companion to NetPeek's macOS app. Nothing in this folder is implemented yet —
no `.sln`, no project files — by design, until this roadmap is reviewed and
approved. The folder skeleton (`NetPeek/`, `Assets/`, `Resources/`) is
reserved so the eventual C# project has a home without a later reorg.

## Guiding principle

**This is not a port.** The macOS app's SwiftUI code, view models, and even
its data-collection strategy (ntstat) are Apple-specific and do not transfer.
The Windows app shares NetPeek's *product identity* — name, brand, feature
set, and release cadence — not its code or its interaction patterns. It
should feel like Microsoft designed it: Fluent Design, Mica, a System Tray
icon, `NavigationView` + Settings cards, native toast notifications. Anyone
who has used a well-built WinUI 3 app should feel instantly at home; anyone
who has used NetPeek on Mac should recognize the *feature set*, not the UI.

## Stack

| Layer | Choice | Why |
|---|---|---|
| UI framework | **WinUI 3** (Windows App SDK) | Current, actively developed native Windows UI stack; Fluent Design by default; first-class Mica/Acrylic support |
| Language | **C#** | Standard for WinUI 3; best tooling, best library ecosystem for Win32 interop |
| Architecture | **MVVM** | Idiomatic for WinUI/XAML; `CommunityToolkit.Mvvm` for `ObservableObject`/`RelayCommand` source generators |
| Packaging | MSIX where possible, unpackaged EXE for portable builds | Matches the two-artifact release requirement (installer + portable zip) |

## Native Windows UX (do NOT imitate macOS)

- **System Tray**: WinUI 3 has no built-in tray-icon API; use
  [`H.NotifyIcon.WinUI`](https://github.com/HavenDV/H.NotifyIcon) (actively
  maintained, MIT-licensed) for the tray icon + context menu — the Windows
  analog of the menu bar item, but native to Windows conventions (left-click
  behavior, balloon/toast notifications, system tray overflow).
- **Mica / Acrylic**: `SystemBackdrop` API — `MicaBackdrop` for the main
  window (matches File Explorer, Settings), `DesktopAcrylicBackdrop` for
  transient surfaces (flyouts, the tray's mini-popup), matching Windows 11's
  own material language.
- **Navigation**: `NavigationView` in the left-pane style (Windows 11 Settings
  app pattern) for Overview / Applications / Connections / History /
  Settings — the Windows-native counterpart to the macOS
  `NavigationSplitView` sidebar, but styled and behaviorally Fluent (auto-
  collapse to a hamburger menu on narrow widths, not a manual breakpoint).
- **Settings page**: `SettingsCard` / `SettingsExpander` controls from
  `CommunityToolkit.WinUI.Controls` — the exact visual language of the native
  Windows 11 Settings app. Do not build a macOS-style grouped `Form`.
- **Notifications**: `Microsoft.Windows.AppNotifications` (Windows App SDK)
  for native toast notifications — used for future bandwidth-alert /
  unusual-activity features, matching Windows 11's notification center
  and Focus Assist rules automatically.

## The core technical unknown: a Windows ntstat equivalent

macOS M0 spent real effort discovering that per-flow, per-process byte
counts require the private `ntstat` kernel-control interface (see
[../macos/docs/M0-FINDINGS.md](../macos/docs/M0-FINDINGS.md)). Windows has no
direct analog, but has several public, documented candidates worth an
equivalent M0 spike before real implementation starts:

1. **IP Helper API** (`iphlpapi.dll`): `GetExtendedTcpTable` /
   `GetExtendedUdpTable` — public, documented, gives live TCP/UDP connections
   **with owning PID**, no elevation required. This alone covers the
   "Connections" and "Applications" list (who's connected to what), directly
   analogous to `ConnectionEnumerator` on macOS.
2. **Per-connection byte counters**: `GetPerTcpConnectionEStats` /
   `GetPerUdpConnectionEStats` (also `iphlpapi.dll`) can report estimated
   bandwidth per TCP connection once enabled via
   `SetPerTcpConnectionEStats` — the closest public analog to ntstat's
   per-flow counters. Needs validation: overhead, whether it requires admin
   rights in practice, and accuracy versus a real transfer (the same
   discipline as the macOS M0 loopback-transfer test).
3. **Interface-level throughput**: `GetIfTable2` / `MIB_IF_ROW2` — public,
   trivial, directly analogous to macOS's `NET_RT_IFLIST2` (`InterfaceSampler`).
4. **Fallback if per-connection counters prove unreliable**: ETW
   (Event Tracing for Windows) with the `Microsoft-Windows-TCPIP` provider —
   more powerful, more complex, and closer in spirit to a privileged
   interface; treat as a stretch option, not the default plan.

**Recommendation**: a Windows M0, mirroring the macOS one exactly in
discipline — prototype `GetExtendedTcpTable` + `GetPerTcpConnectionEStats`
against a real, known-size transfer before committing to the data
architecture. Do not assume the API behaves as documented; verify it, the
same lesson macOS M0 and the M1.5 interface-counter bug both taught us.

## Feature parity target (matches the macOS beta)

| Feature | macOS (shipped) | Windows (planned) |
|---|---|---|
| Live bandwidth | Menu bar rates | Tray icon flyout |
| Per-app bandwidth | Applications table | Same, `NavigationView` page |
| Active connections | Connections inspector | Same, native `DataGrid`/`ListView` |
| History | 24h chart + today | Same scope initially (parity with beta, not with a future macOS M3) |
| Settings | SwiftUI `Form` | `SettingsCard` page |
| Export | (not yet on macOS) | Build alongside whichever platform gets it first |
| Auto-update | Sparkle 2 | Velopack — see [docs/AUTO-UPDATE.md](../../docs/AUTO-UPDATE.md) |
| Native installer | DMG | MSIX/EXE installer + portable ZIP |
| Notifications | (not yet on macOS) | `AppNotifications`, build alongside whichever platform gets it first |

## Suggested milestone plan (not started)

- **W0** — Data-source spike (the `iphlpapi.dll` validation above). Output:
  a throwaway-free, tested C# console/xunit project proving per-connection
  PID + byte-count attribution, same rigor as macOS M0.
- **W1** — Tray icon + flyout MVP: live system throughput, `H.NotifyIcon`,
  Mica flyout.
- **W2** — Main window shell: `NavigationView`, Overview page, MVVM
  scaffolding (`CommunityToolkit.Mvvm`).
- **W3** — Applications + Connections pages.
- **W4** — History (minimal, matching current macOS beta scope).
- **W5** — Settings page (`SettingsCard`), packaging (MSIX + portable EXE),
  Velopack integration, first Windows beta.

This mirrors the macOS project's own incremental discipline: data-source
validation before UI, benchmark/commit/tag at each milestone, and a beta
before chasing parity with macOS's more advanced (still-unshipped) features.
