# Auto-update strategy (cross-platform)

## macOS: Sparkle 2

[Sparkle](https://sparkle-project.org) is the de facto standard for
non-App-Store macOS auto-update — used by countless native Mac apps
(including many in NetPeek's own reference set: Stats, and others in that
tier). Version 2 is actively maintained, supports EdDSA signing, delta
updates, and integrates as a plain Swift Package dependency. Given NetPeek is
already distributing outside the App Store (a DMG, ad-hoc signed, per
[docs/RELEASE-PROCESS.md](RELEASE-PROCESS.md)), Sparkle is the obvious and
uncontested choice — there isn't a credible competing option for this case.
Integration point: [apps/macos/Sparkle/README.md](../apps/macos/Sparkle/README.md)
(not yet wired up).

## Windows: Velopack (recommended over Squirrel.Windows)

The user's brief named both as candidates. **Recommendation: Velopack.**

| | Squirrel.Windows | Velopack |
|---|---|---|
| Maintenance status | Effectively dormant; last substantial development years ago | Actively developed (2023–present) |
| Author | Paul Betts (original) | Caelan Sayler — the same author, writing an explicit successor to fix Squirrel's long-standing issues |
| Platforms | Windows only | Windows, macOS, Linux (only Windows needed here, but no re-tooling if that ever changes) |
| Update source | Custom feed or NuGet-style repo | First-class GitHub Releases support out of the box |
| Installer + portable | Requires separate tooling/config | Both installer and portable modes natively supported |
| Delta updates | Yes, but with known reliability issues in practice | Yes, redesigned for reliability |
| Code signing | Manual integration | Built-in support |
| CI ergonomics | Older, less scriptable tooling | Modern CLI (`vpk`), scripts cleanly in CI |

Velopack is, in effect, "Squirrel.Windows done right by the same person who
wrote it the first time" — it directly targets Squirrel's known pain points
(signing, delta reliability, installer/portable duality) while keeping the
same conceptual model (a lightweight self-updating installer, not MSI-heavy
enterprise deployment tooling). It also maps directly onto this project's
distribution plan: NetPeek already publishes to GitHub Releases, and Velopack
reads a GitHub Releases feed natively — no separate update-server
infrastructure to run or maintain, matching how Sparkle's appcast will be
hosted for macOS (see `shared/appcast/`).

## Shared appcast/feed hosting

`shared/appcast/` is the common home for both platforms' update feeds:
- `shared/appcast/appcast.xml` — Sparkle's feed for macOS.
- Velopack reads GitHub Releases directly, so Windows may not need a
  duplicate feed file here; if a mirrored/static feed ever becomes useful
  (e.g. for a CDN-hosted fallback), it lands in this same folder for
  symmetry.

Neither is wired up yet — this section documents the plan so the folder
structure doesn't need to change when it is.
