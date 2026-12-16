#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE="$ROOT_DIR/dist/ChatLingo.app"
TARGET_APP="/Applications/ChatLingo.app"

if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "dist/ChatLingo.app not found; building first..."
  "$ROOT_DIR/scripts/build.sh"
fi

echo "==> Installing ChatLingo.app to $TARGET_APP ..."
rm -rf "$TARGET_APP"
cp -R "$APP_BUNDLE" "$TARGET_APP"
echo "SUCCESS: Installed to $TARGET_APP"
echo "Next step: Open ChatLingo from /Applications and grant Accessibility permission in System Settings."
