#!/bin/bash
# Run NetPeekCore's swift-testing suite under Command Line Tools (no Xcode).
#
# `swift test` can't bootstrap here because SwiftPM's test runner needs
# XCTest, which the CLT toolchain doesn't ship — but the newer `Testing`
# framework and its macro plugin ARE present, just off the default search
# paths. This script compiles the real source + test files (no duplication)
# into a single runner binary and executes them via swift-testing's entry
# point. Once full Xcode is installed, plain `swift test` works too and is
# preferred; this stays as the CLT fallback and a field diagnostic.
set -euo pipefail

PKG="$(cd "$(dirname "$0")/.." && pwd)"
CLT="$(xcode-select -p)"
FW="$CLT/Library/Developer/Frameworks"
INTEROP="$CLT/Library/Developer/usr/lib"
PLUGIN="$CLT/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
BUILD="$PKG/.build/clt-tests"

for path in "$FW/Testing.framework" "$PLUGIN" "$INTEROP/lib_TestingInterop.dylib"; do
    [ -e "$path" ] || { echo "error: missing $path (need CLT with swift-testing)"; exit 1; }
done

mkdir -p "$BUILD"

# Collect .swift files safely (the repo path contains spaces; the volume
# also litters AppleDouble "._*" files that must be excluded). Written for
# bash 3.2 — macOS's default — so no namerefs.
CORE_SOURCES=()
while IFS= read -r -d '' f; do CORE_SOURCES+=("$f"); done \
    < <(find "$PKG/Sources/NetPeekCore" -name '*.swift' ! -name '._*' -print0)
TEST_SOURCES=()
while IFS= read -r -d '' f; do TEST_SOURCES+=("$f"); done \
    < <(find "$PKG/Tests/NetPeekCoreTests" -name '*.swift' ! -name '._*' -print0)

# Compile the C shim.
clang -c "$PKG/Sources/CNetPeek/shim.c" \
    -I "$PKG/Sources/CNetPeek/include" \
    -o "$BUILD/shim.o"

# Build NetPeekCore as its own module (with -enable-testing so the test
# files' `@testable import` works), mirroring how SwiftPM builds it.
swiftc \
    -emit-module -emit-library -static \
    -module-name NetPeekCore \
    -enable-testing \
    -swift-version 6 \
    -I "$PKG/Sources/CNetPeek/include" \
    -emit-module-path "$BUILD/NetPeekCore.swiftmodule" \
    -o "$BUILD/libNetPeekCore.a" \
    "${CORE_SOURCES[@]}"

# swift-testing needs an entry point; SwiftPM injects one, so it lives here
# (not in the test sources) to avoid a duplicate @main under `swift test`.
cat > "$BUILD/main.swift" <<'SWIFT'
import Testing
@main struct CLTTestRunner {
    static func main() async { await Testing.__swiftPMEntryPoint() as Never }
}
SWIFT

# Compile the test files against that module + swift-testing, into a runner.
swiftc \
    -parse-as-library \
    -swift-version 6 \
    -module-name NetPeekCoreTests \
    -I "$BUILD" \
    -I "$PKG/Sources/CNetPeek/include" \
    -F "$FW" -framework Testing \
    -load-plugin-library "$PLUGIN" \
    -L "$BUILD" -lNetPeekCore \
    -L "$INTEROP" \
    "$BUILD/shim.o" \
    "${TEST_SOURCES[@]}" \
    "$BUILD/main.swift" \
    -o "$BUILD/runner"

echo "=== running NetPeekCore tests (CLT swift-testing) ==="
DYLD_FRAMEWORK_PATH="$FW" DYLD_LIBRARY_PATH="$INTEROP" "$BUILD/runner" "$@"
