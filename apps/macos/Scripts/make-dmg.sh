#!/bin/bash
# Build a Release NetPeek.app and package it into an installable DMG.
#
# The app is signed to run locally (ad-hoc). It is not notarized — no Apple
# Developer account is assumed — so on first launch from Finder macOS
# Gatekeeper shows an "unidentified developer" prompt; right-click → Open
# (once) allows it. See the README for install steps.
set -euo pipefail

# ROOT = apps/macos (this script's parent dir) — where NetPeek.xcodeproj lives.
# REPO_ROOT = the repository root — where releases/ lives (see docs/RELEASE-PROCESS.md).
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO_ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
VERSION="0.2.0-beta"
BUILD_DIR="$(mktemp -d)"
RELEASE_DIR="$REPO_ROOT/releases/macOS/v$VERSION"
DMG="$RELEASE_DIR/NetPeek-$VERSION.dmg"
mkdir -p "$RELEASE_DIR"

echo "▸ Building Release…"
xcodebuild -project "$ROOT/NetPeek.xcodeproj" -scheme NetPeek \
    -configuration Release -derivedDataPath "$BUILD_DIR" build >/dev/null

APP="$BUILD_DIR/Build/Products/Release/NetPeek.app"
[ -d "$APP" ] || { echo "error: build did not produce NetPeek.app"; exit 1; }

echo "▸ Staging…"
STAGING="$(mktemp -d)"
cp -R "$APP" "$STAGING/NetPeek.app"
ln -s /Applications "$STAGING/Applications"

echo "▸ Creating DMG…"
rm -f "$DMG"
hdiutil create -volname "NetPeek $VERSION" -srcfolder "$STAGING" \
    -ov -format UDZO "$DMG" >/dev/null

rm -rf "$BUILD_DIR" "$STAGING"
echo "✓ $DMG"
codesign -dv "$APP" 2>&1 | grep -i "Signature" || true
