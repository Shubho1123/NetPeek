# Colors

Reserved for the brand color spec (e.g. a small JSON/YAML token file: accent,
download/upload semantic colors, etc.) that both platforms' native
implementations reference as the source of truth, each expressed in that
platform's own idiom — `Color`/`Assets.xcassets` color sets on macOS,
`Brush`/`ResourceDictionary` on Windows. Sharing the *values*, never the
rendering code, per this project's "never compromise the native experience
for code sharing" principle. Nothing here yet — today the macOS app defines
its palette directly in `apps/macos/Sources/Theme.swift`.
