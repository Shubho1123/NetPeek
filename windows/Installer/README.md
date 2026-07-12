# Installer (Velopack — arrives in M6)

Not implemented yet. This is where Velopack's packaging config and any
release-build scripts will live once M6 (Settings polish, export, auto
update, installer) starts.

## Plan (see `../README.md` for the full rationale)

- **Velopack**, not Squirrel.Windows — an actively-maintained rewrite by
  Squirrel.Windows's original author, with native GitHub Releases support,
  built-in code signing, and first-class support for both an installer and
  a portable build from the same publish output.
- Velopack requires an **unpackaged** app (it updates by replacing files in
  place and relaunching) — this is why `NetPeek.csproj` is configured with
  `WindowsPackageType=None` from the start, not added later.
- Expected output per release (matching the macOS DMG's role):
  - `NetPeekSetup.exe` — the installer, produced by `vpk pack`.
  - `NetPeekPortable.zip` — the same publish output, zipped, no installer.
- Auto-update requirements once implemented: automatic background update
  checks, a manual "Check for Updates" (already stubbed in the tray menu —
  see `MainViewModel.CheckForUpdatesCommand`), silent download, user
  approval before install, and a restart-to-apply flow.
