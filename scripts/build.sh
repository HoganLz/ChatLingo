#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/ChatLingo.app"
STAGE_DIR="$ROOT_DIR/.build/stage"
STAGE_APP="$STAGE_DIR/ChatLingo.app"

echo "==> Building ChatLingo for Intel macOS (x86_64)..."

if [[ -f "/Library/Developer/CommandLineTools/usr/include/swift/module.modulemap" && -f "/Library/Developer/CommandLineTools/usr/include/swift/bridging.modulemap" ]]; then
  echo "ERROR: Cannot compile Swift because CommandLineTools has conflicting SwiftBridging modulemaps."
  exit 1
fi

cd "$ROOT_DIR"

BIN_PATH=""
if swift build -c release --arch x86_64 --product ChatLingo; then
  BIN_PATH="$(swift build -c release --arch x86_64 --show-bin-path)/ChatLingo"
else
  echo "SwiftPM build failed; aborting without modifying existing $APP_BUNDLE."
  exit 1
fi

if [[ ! -x "$BIN_PATH" ]]; then
  echo "ERROR: Compiled binary not found at $BIN_PATH"
  exit 1
fi

# Build into staging directory first so any failure NEVER overwrites the working dist/ChatLingo.app
echo "==> Staging $STAGE_APP ..."
rm -rf "$STAGE_APP"
mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Resources"

cp "$BIN_PATH" "$STAGE_APP/Contents/MacOS/ChatLingo"
cp "$ROOT_DIR/Resources/Info.plist" "$STAGE_APP/Contents/Info.plist"
cp "$ROOT_DIR/scripts/argos_bridge.py" "$STAGE_APP/Contents/Resources/argos_bridge.py"
for icon_asset in AppIcon.icns AppIcon-1024.png MenuBarIconTemplate.png MenuBarIconTemplate@2x.png; do
  if [[ -f "$ROOT_DIR/Resources/$icon_asset" ]]; then
    cp "$ROOT_DIR/Resources/$icon_asset" "$STAGE_APP/Contents/Resources/$icon_asset"
  fi
done
chmod +x "$STAGE_APP/Contents/MacOS/ChatLingo" "$STAGE_APP/Contents/Resources/argos_bridge.py"

# Preserve existing bundled Python runtime without risking loss if signing fails
if [[ -d "$APP_BUNDLE/Contents/Resources/runtime" ]]; then
  echo "==> Copying existing bundled Python runtime into staging bundle..."
  cp -a "$APP_BUNDLE/Contents/Resources/runtime" "$STAGE_APP/Contents/Resources/runtime"
elif [[ "${BUNDLE_PYTHON_RUNTIME:-0}" == "1" ]]; then
  "$ROOT_DIR/scripts/bundle_runtime.sh" "x86_64" "$STAGE_APP"
fi

# Sign & verify in staging BEFORE touching dist/ChatLingo.app
"$ROOT_DIR/scripts/sign_app.sh" "$STAGE_APP" dev

echo "==> Atomically promoting verified bundle to $APP_BUNDLE ..."
mkdir -p "$DIST_DIR"
OLD_BACKUP="$STAGE_DIR/ChatLingo.app.prev"
rm -rf "$OLD_BACKUP"
if [[ -d "$APP_BUNDLE" ]]; then
  mv "$APP_BUNDLE" "$OLD_BACKUP"
fi
mv "$STAGE_APP" "$APP_BUNDLE"
rm -rf "$OLD_BACKUP"

echo "==> Verifying architecture:"
file "$APP_BUNDLE/Contents/MacOS/ChatLingo"
echo "SUCCESS: Built and verified $APP_BUNDLE"
