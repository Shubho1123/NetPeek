# Assets (Windows-specific brand exports)

Reserved for Windows-specific brand assets beyond the app/tray icon (e.g.
Microsoft Store listing images, MSIX tile assets if this app is ever
packaged). Nothing here yet.

The actual app/taskbar/tray icon lives at
[`../NetPeek/Assets/AppIcon.ico`](../NetPeek/Assets/AppIcon.ico) — a
multi-resolution (16/32/64/128/256) `.ico` synthesized directly from the
macOS app's existing icon art
(`../../NetPeek/Assets.xcassets/AppIcon.appiconset/`), so both platforms
ship the same visual identity without duplicating source art.
