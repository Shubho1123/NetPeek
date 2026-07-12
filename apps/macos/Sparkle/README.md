# Sparkle (reserved — not yet integrated)

This folder is the integration point for [Sparkle 2](https://sparkle-project.org),
the auto-update framework for the macOS app. **Nothing here is wired up yet** —
NetPeek does not currently auto-update.

## When this is implemented, it will hold

- `SUPublicEDKey` handling notes / key-generation instructions (the private
  signing key itself must **never** be committed — it lives outside the repo,
  e.g. in the release maintainer's keychain or a secrets manager).
- Any Sparkle-specific configuration (e.g. a custom `SUUpdaterDelegate` if
  NetPeek needs update-gating logic beyond Sparkle's defaults).

## How it fits together

- Sparkle is added as a Swift Package dependency of the `NetPeek` app target
  (not `NetPeekCore` — auto-update is app-layer, not core logic).
- `SUFeedURL` in `Resources/NetPeek.entitlements`'s sibling `Info.plist`
  settings (via `GENERATE_INFOPLIST_FILE` build settings, or an
  `INFOPLIST_KEY_SUFeedURL` entry) points at the shared appcast:
  `../../shared/appcast/appcast.xml` (see [../../shared/appcast/README.md](../../shared/appcast/README.md)).
- Each release publishes an updated `appcast.xml` entry alongside the signed
  DMG in `releases/macOS/vX.Y.Z/`.

See [docs/AUTO-UPDATE.md](../../docs/AUTO-UPDATE.md) for the cross-platform
auto-update strategy and why Sparkle 2 is the right choice for macOS.
