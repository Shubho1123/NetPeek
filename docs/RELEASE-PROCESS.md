# Release structure (cross-platform)

## Local `releases/` layout

```
releases/
├── macOS/
│   └── v0.3.0/
│       └── NetPeek.dmg
└── Windows/
    └── v0.3.0/
        ├── NetPeekSetup.exe
        └── NetPeekPortable.zip
```

Binaries under `releases/` are **not committed to git** (they're large and
disposable — `.gitignore` excludes `*.dmg`, `*.exe`, `*.zip`). The folder
structure itself, and this document, are tracked so the convention is
discoverable. `apps/macos/Scripts/make-dmg.sh` writes its output here
(`releases/macOS/v<version>/`).

## GitHub Releases

Each tagged release publishes:

- **macOS**: the signed DMG.
- **Windows**: the installer (`.exe`) and a portable ZIP, once the Windows
  app exists (see [../apps/windows/README.md](../apps/windows/README.md)).
- **Release notes**: human-written, summarizing what changed for users (not
  a commit log dump). Drafted alongside `shared/release-notes/` so the same
  copy can feed both the GitHub release body and (later) an in-app "what's
  new" surface if one gets built.

## Versioning

A single version number applies to both platforms per release (e.g.
`v0.3.0` ships as both `NetPeek.dmg` and `NetPeekSetup.exe` from the same
tag), even if one platform lags behind in features — this keeps "what
version am I on" meaningful across the product, not just per-binary.
