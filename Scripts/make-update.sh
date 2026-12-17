#!/bin/bash
# Build the auto-update payload for a release:
#   NetPeek-<version>.zip   the app, zipped with ditto
#   update.json             the feed NetPeek polls
# Upload BOTH as assets of the GitHub release (mark it "latest"); the app reads
# https://github.com/shubho1123/NetPeek/releases/latest/download/update.json
#
#   bash Scripts/make-update.sh [--consent] ["Release notes"]
#
# A patch bump (0.2.1 → 0.2.2) installs silently on users' Macs; a minor or
# major bump notifies them. --consent forces a notification even for a patch.
# Signing needs the release key from `swift Scripts/update-sign.swift keygen`.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONSENT=false
if [ "${1:-}" = "--consent" ]; then CONSENT=true; shift; fi
NOTES="${1:-}"

VERSION="$(xcodebuild -project "$ROOT/NetPeek.xcodeproj" -scheme NetPeek \
    -configuration Release -showBuildSettings 2>/dev/null \
    | awk -F' = ' '/ MARKETING_VERSION /{print $2; exit}')"
[ -n "$VERSION" ] || { echo "error: could not read MARKETING_VERSION"; exit 1; }

BUILD_DIR="$(mktemp -d)"
OUT="$ROOT/build/update"
mkdir -p "$OUT"
ZIP="$OUT/NetPeek-$VERSION.zip"

echo "▸ Building Release $VERSION…"
xcodebuild -project "$ROOT/NetPeek.xcodeproj" -scheme NetPeek \
    -configuration Release -derivedDataPath "$BUILD_DIR" build >/dev/null
APP="$BUILD_DIR/Build/Products/Release/NetPeek.app"
[ -d "$APP" ] || { echo "error: build did not produce NetPeek.app"; exit 1; }

echo "▸ Zipping…"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

echo "▸ Signing…"
SHA="$(shasum -a 256 "$ZIP" | awk '{print $1}')"
SIG="$(swift "$ROOT/Scripts/update-sign.swift" sign "$ZIP")"

URL="https://github.com/shubho1123/NetPeek/releases/download/v$VERSION/NetPeek-$VERSION.zip"
python3 - "$OUT/update.json" "$VERSION" "$URL" "$SHA" "$SIG" "$NOTES" "$CONSENT" <<'PY'
import json, sys
out, version, url, sha, sig, notes, consent = sys.argv[1:]
feed = {"version": version, "url": url, "sha256": sha, "signature": sig,
        "minimumSystemVersion": "14.0"}
if notes: feed["notes"] = notes
if consent == "true": feed["requiresConsent"] = True
json.dump(feed, open(out, "w"), indent=2)
PY

rm -rf "$BUILD_DIR"
echo "✓ $ZIP"
echo "✓ $OUT/update.json"
echo "Upload both to the GitHub release tagged v$VERSION and mark it latest."
