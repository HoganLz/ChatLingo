#!/usr/bin/env bash
set -euo pipefail

# Audits a packaged ChatLingo.app for standalone readiness:
#   - Architecture slices (lipo -info)
#   - Dynamic libraries (otool -L; fails if any developer paths like /usr/local, /opt/homebrew, /Users exist)
#   - Info.plist minimum macOS version & version strings
#   - Bundled resources & runtime presence
#   - Code signature & Gatekeeper status

APP_BUNDLE="${1:-dist/ChatLingo.app}"

if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "ERROR: App bundle not found at $APP_BUNDLE"
  exit 1
fi

MAIN_BIN="$APP_BUNDLE/Contents/MacOS/ChatLingo"
INFO_PLIST="$APP_BUNDLE/Contents/Info.plist"

echo "=================================================="
echo "ChatLingo Standalone Bundle Audit: $APP_BUNDLE"
echo "=================================================="

echo "[1] Binary Architectures:"
lipo -info "$MAIN_BIN"

echo ""
echo "[2] Dynamic Library Dependency Check (otool -L):"
otool -L "$MAIN_BIN"
if otool -L "$MAIN_BIN" | grep -E "(/usr/local/|/opt/homebrew/|/Users/)" >/dev/null 2>&1; then
  echo "FAIL: Main binary links against non-system developer paths!"
  exit 1
else
  echo "PASS: Main binary links only against macOS system frameworks/libraries."
fi

echo ""
echo "[3] Info.plist Metadata:"
echo "  CFBundleIdentifier       : $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INFO_PLIST")"
echo "  CFBundleShortVersion     : $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INFO_PLIST")"
echo "  LSMinimumSystemVersion   : $(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$INFO_PLIST")"

echo ""
echo "[4] Bundled Translation Resources:"
if [[ -f "$APP_BUNDLE/Contents/Resources/argos_bridge.py" ]]; then
  echo "  PASS: argos_bridge.py present"
else
  echo "  FAIL: argos_bridge.py missing"
  exit 1
fi

if [[ -x "$APP_BUNDLE/Contents/Resources/runtime/bin/python3" ]]; then
  echo "  PASS: Standalone bundled Python runtime present"
else
  echo "  WARN: Standalone Python runtime NOT bundled in this build (run with BUNDLE_PYTHON_RUNTIME=1 for full offline distribution)"
fi

echo ""
echo "[5] Code Signature & Gatekeeper:"
codesign -dv --verbose=2 "$APP_BUNDLE" 2>&1 || true
spctl -a -vv "$APP_BUNDLE" 2>&1 || echo "  NOTE: Not Gatekeeper-notarized (expected for local ad-hoc dev builds)."

echo ""
echo "Audit finished."
