#!/bin/bash
# Builds Apple Silicon (arm64) "Mac Explorer.app" into $HOME/Library/Caches/MacExplorerBuild.
# Usage: ./build.sh [debug|release|test]
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="MacExplorer"
BUNDLE_NAME="Mac Explorer"
BUILD_DIR="${MAC_EXPLORER_BUILD_DIR:-$HOME/Library/Caches/MacExplorerBuild}"
APP="$BUILD_DIR/$BUNDLE_NAME.app"
MODE="${1:-debug}"

SDK="$(xcrun --show-sdk-path)"
MIN_MACOS="14.0"
ARCH="arm64"

if [ "$MODE" = "release" ] || [ "$MODE" = "--release" ]; then
    OPTIMIZATION=(-O -whole-module-optimization)
else
    OPTIMIZATION=(-Onone -g)
fi

SOURCES=()
while IFS= read -r file; do SOURCES+=("$file"); done < <(find Sources -name '*.swift' | sort)

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "Compiling ${#SOURCES[@]} Swift files for $ARCH-apple-macos$MIN_MACOS ($MODE)…"
swiftc -swift-version 6 -sdk "$SDK" -target "$ARCH-apple-macos$MIN_MACOS" "${OPTIMIZATION[@]}" \
    "${SOURCES[@]}" -o "$APP/Contents/MacOS/$APP_NAME"

architectures="$(lipo -archs "$APP/Contents/MacOS/$APP_NAME")"
if [ "$architectures" != "$ARCH" ]; then
    echo "Expected $ARCH for $APP/Contents/MacOS/$APP_NAME, found $architectures" >&2
    exit 1
fi

find "$APP" -name '*.dSYM' -type d -prune -exec rm -rf {} + 2>/dev/null || true

cp Resources/Info.plist "$APP/Contents/Info.plist"
if [ -f Resources/MacExplorer.icns ]; then
    cp Resources/MacExplorer.icns "$APP/Contents/Resources/MacExplorer.icns"
fi
printf 'APPL????' > "$APP/Contents/PkgInfo"

codesign --force --deep --sign - "$APP" >/dev/null
codesign --verify --strict "$APP"

touch "$BUILD_DIR/.metadata_never_index"
echo "Built $APP"
lipo -info "$APP/Contents/MacOS/$APP_NAME"

if [ "$MODE" = "test" ] || [ "$MODE" = "--test" ]; then
    echo ""
    "$APP/Contents/MacOS/$APP_NAME" --self-test
fi
