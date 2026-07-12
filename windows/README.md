# NetPeek for Windows

A native Windows companion to [NetPeek for macOS](../README.md) — the same
product, built from scratch as a first-class Windows application. This is
**not a port and not a cross-platform UI**: no code, no UI patterns, and no
files are shared with the macOS app. The macOS app is the reference
implementation for *behavior*; this app follows Windows' own Fluent Design
and Windows 11 conventions for everything else.

**Status: M1 — solution scaffold, tray icon, dashboard shell, Settings.**
Not yet functional beyond that (no live network data — that's M2).

## ⚠️ Verification limitation — read this before building

**This code was written on macOS and has never been compiled.** There is no
Windows machine, no `dotnet` CLI, and no WinUI 3/Windows App SDK tooling
available in the environment that authored it — WinUI 3 fundamentally
requires the Windows Runtime, which doesn't exist on macOS regardless of
what code is written. What *was* verified, without a compiler:

- Every `.xaml`/`.csproj`/`.manifest` file is well-formed XML.
- Every XAML file's `x:Class` matches its code-behind's actual namespace and
  class name (a common source of "InitializeComponent does not exist"
  errors).
- Brace-balance sanity across every `.cs` file.
- The app icon (`NetPeek/Assets/AppIcon.ico`) is a real, structurally valid
  multi-resolution `.ico`, synthesized directly from the macOS app's own
  icon art — not a placeholder that will fail to load.

What was **not** and **could not** be verified: actual compilation, NuGet
package resolution, XAML markup compilation, or running the app. **The
first thing to do is open `NetPeek.sln` in Visual Studio 2022 (with the
"Windows application development" workload) and build it.** If you hit
errors, the likeliest sources, in order of likelihood, are:

1. **NuGet package versions** — pinned to what was current/plausible at
   time of writing (e.g. `Microsoft.WindowsAppSDK 1.6.250108002`,
   `H.NotifyIcon.WinUI 2.1.3`). If restore fails, let NuGet suggest the
   latest stable version of whichever package is flagged.
2. **`H.NotifyIcon.WinUI`'s exact API surface** (`MainWindow.xaml`'s
   `TaskbarIcon`) — this is the single highest-risk area in this
   milestone. `ToolTipText` and `ContextFlyout` are the library's oldest,
   most stable members; `LeftClickCommand` is a newer addition I'm less
   certain of by exact name. If it doesn't resolve, check the
   [H.NotifyIcon GitHub samples](https://github.com/HavenDV/H.NotifyIcon)
   for the current equivalent (older versions used a plain click event
   instead of a bindable command).
3. **`Window.Closed`'s cancelable `Handled` property** (`MainWindow.xaml.cs`,
   used to hide-to-tray instead of quitting) — a genuinely quirky WinUI 3
   API (despite the past-tense name, it fires before the window is
   destroyed and can be canceled). I'm fairly confident of this one, but
   it's on the list because it's unusual enough to double-check.

Please report any build errors back and I'll fix them — that tight feedback
loop (you build on Windows, paste the error, I patch the code) is how this
should proceed given the tooling gap.

## Tech stack

- **C# / .NET 8**, **WinUI 3** (Windows App SDK 1.6), **MVVM**
  (`CommunityToolkit.Mvvm` — `ObservableObject`, `[ObservableProperty]`,
  `[RelayCommand]` source generators).
- **Unpackaged** deployment (`WindowsPackageType=None`, no MSIX) —
  required for Velopack (see `Installer/README.md`), which updates by
  replacing files in place and relaunching, incompatible with MSIX's
  immutable package model. This is why the project is unpackaged from M1,
  not retrofitted later.
- `Microsoft.Extensions.Hosting` + DI purely for a clean service
  architecture — no hosted background services yet (M2's network-monitor
  polling loop is the natural first one).

## Project layout

```
windows/
├── NetPeek.sln
├── NetPeek/
│   ├── NetPeek.csproj
│   ├── app.manifest              DPI awareness, asInvoker (no admin needed)
│   ├── App.xaml(.cs)             composition root: DI host, tray-only launch
│   ├── MainWindow.xaml(.cs)      dashboard shell: Mica, NavigationView, tray icon
│   ├── Assets/AppIcon.ico        real, synthesized from the macOS app's icon art
│   ├── Models/AppSettings.cs     mirrors macOS Settings.swift's shape
│   ├── Services/                ISettingsService (JSON file), IStartupService (registry Run key)
│   ├── ViewModels/               MainViewModel (tray commands), SettingsViewModel, PlaceholderViewModel
│   └── Views/                   SettingsPage (real), PlaceholderPage (Overview/Applications/Connections/History — M2-M5)
├── Assets/                      Windows-specific brand exports (reserved)
├── Resources/                   localization/license text (reserved)
├── Installer/                   Velopack packaging — arrives in M6
└── README.md                    this file
```

## Design decisions worth knowing about

- **Tray-only on launch, hide-not-close.** `App.OnLaunched` constructs
  `MainWindow` but never activates it — only the tray's "Open Dashboard" (or
  left-click) shows it. Closing the window (titlebar X) hides it back to
  the tray; only the tray menu's "Quit" actually exits. This is the direct
  Windows-idiomatic analog of the macOS app being a menu-bar-only agent
  that opens a dashboard window on demand.
- **Settings persist as a plain JSON file** at
  `%LOCALAPPDATA%\NetPeek\settings.json`, not `Windows.Storage.ApplicationData`.
  That API's unpackaged-app support depends on Windows App SDK bootstrap
  details that are easy to get subtly wrong, and there's no compiler here to
  catch a mistake — plain file I/O has no such failure mode.
- **Launch-at-login via the registry Run key**
  (`HKCU\Software\Microsoft\Windows\CurrentVersion\Run`), the standard
  mechanism for unpackaged apps — no Task Scheduler, no MSIX startup-task
  registration (both assume packaging models this app deliberately avoids).
- **`SettingsCard`/`SettingsExpander`** (from
  `CommunityToolkit.WinUI.Controls.SettingsControls`) give the Settings page
  the exact native Windows 11 Settings-app look, per the "do NOT imitate
  macOS" directive — deliberately not a plain grouped form.
- **Mica, not Acrylic**, on the main window — Mica is Fluent Design's
  material for primary app surfaces (File Explorer, Settings); Acrylic is
  reserved for transient surfaces (flyouts, menus), which WinUI 3 supplies
  automatically for `MenuFlyout`/`ContextFlyout` without extra code.

## Milestone plan

Building incrementally, per-milestone build verification (on your Windows
machine, given the tooling gap above), matching the macOS project's own
discipline:

- **M1 (this milestone)** — WinUI project, system tray, native window,
  Settings, basic architecture.
- **M2** — Live bandwidth monitor, Overview page. The core open question:
  a Windows equivalent of ntstat. Leading candidates:
  `GetExtendedTcpTable`/`GetExtendedUdpTable` (per-connection PID, public,
  no elevation) for connection enumeration, and
  `GetPerTcpConnectionEStats`/`SetPerTcpConnectionEStats` for per-connection
  byte counters (needs its own validation spike, the Windows equivalent of
  the macOS project's ntstat M0 — see the root
  [Windows roadmap notes](../docs/) if present, or treat this README as
  the current source of truth since that's where this plan lives now).
- **M3** — Applications page (sortable/searchable per-app bandwidth table,
  expandable to connections).
- **M4** — Connections page (live inspector: host, IP, port, protocol,
  state, rates, duration).
- **M5** — History (24h chart + today, matching the macOS beta's scope —
  not the 7d/30d analytics macOS itself hasn't built yet).
- **M6** — Settings polish, export, Velopack auto-update (automatic checks,
  manual "Check for Updates" — already stubbed in the tray menu — silent
  download, user approval, restart-to-apply), and the installer
  (`NetPeekSetup.exe` + `NetPeekPortable.zip`).

## Performance targets

- Idle RAM < 30 MB (looser than macOS's < 20 MB — WinUI 3/.NET's baseline
  footprint is higher than a native Swift/AppKit process; this is the
  honest Windows-native equivalent, not an arbitrary number).
- Minimal idle CPU; the network-monitor polling loop (M2+) should mirror the
  macOS app's visibility-gated sampling — full per-connection enumeration
  only while the dashboard is open, a cheap system-wide counter otherwise.
- No memory leaks — particular attention needed around `TaskbarIcon`
  disposal and event-handler unsubscription once more services exist.
