#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
SCRATCH_DIR="${AIRWAVE_SCRATCH_DIR:-/tmp/airwave-build}"
SDK="${SDKROOT:-/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk}"
if [ ! -d "$SDK" ]; then
    SDK="$(xcrun --show-sdk-path)"
fi

echo "Building AirWave (release) with SDK=$SDK..."
SDKROOT="$SDK" swift build -c release --scratch-path "$SCRATCH_DIR"

BIN="$SCRATCH_DIR/release/AirWave"
STAGE_APP="$SCRATCH_DIR/AirWave.app"
APP="$ROOT_DIR/build/AirWave.app"

rm -rf "$STAGE_APP"
mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Resources"
cp "$BIN" "$STAGE_APP/Contents/MacOS/AirWave"
cp "$ROOT_DIR/Resources/Info.plist" "$STAGE_APP/Contents/Info.plist"
chmod +x "$STAGE_APP/Contents/MacOS/AirWave"

xattr -cr "$STAGE_APP"
codesign --force --deep --sign - "$STAGE_APP"

mkdir -p "$ROOT_DIR/build"
rm -rf "$APP"
cp -R "$STAGE_APP" "$APP"

echo "Built: $APP"

if [[ "${1:-}" == "--install" ]]; then
    echo "Installing to /Applications/AirWave.app..."
    rm -rf "/Applications/AirWave.app"
    cp -R "$STAGE_APP" "/Applications/AirWave.app"
    echo "Installed: /Applications/AirWave.app"
fi
