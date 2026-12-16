#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
echo "=================================================="
echo "ChatLingo Environment Check"
echo "=================================================="

echo "[1] macOS Version:"
sw_vers

echo ""
echo "[2] CPU Architecture:"
uname -m

echo ""
echo "[3] Swift & Xcode Toolchain:"
if command -v swift >/dev/null 2>&1; then
  swift --version
else
  echo "  MISSING: swift not found"
fi

ACTIVE_DEV_DIR="$(xcode-select -p 2>/dev/null || echo 'NONE')"
echo "  xcode-select -p: $ACTIVE_DEV_DIR"
if xcodebuild -version >/dev/null 2>&1; then
  xcodebuild -version
else
  echo "  NOTE: Full Xcode.app is NOT active (CommandLineTools only)."
fi

# Detect known Apple CLT incremental update bug where stale module.modulemap conflicts with bridging.modulemap
if [[ -f "/Library/Developer/CommandLineTools/usr/include/swift/module.modulemap" && -f "/Library/Developer/CommandLineTools/usr/include/swift/bridging.modulemap" ]]; then
  echo "  [BLOCKER] Detected conflicting SwiftBridging modulemaps in CommandLineTools:"
  echo "    - /Library/Developer/CommandLineTools/usr/include/swift/module.modulemap (stale)"
  echo "    - /Library/Developer/CommandLineTools/usr/include/swift/bridging.modulemap (current)"
  echo "    Fix: sudo rm -f /Library/Developer/CommandLineTools/usr/include/swift/module.modulemap"
  echo "    Or reinstall CLT: sudo rm -rf /Library/Developer/CommandLineTools && xcode-select --install"
fi

echo ""
echo "[4] WhatsApp Desktop:"
if [[ -d "/Applications/WhatsApp.app" ]]; then
  WA_BID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' /Applications/WhatsApp.app/Contents/Info.plist 2>/dev/null || echo 'unknown')"
  WA_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' /Applications/WhatsApp.app/Contents/Info.plist 2>/dev/null || echo 'unknown')"
  echo "  Installed: YES (/Applications/WhatsApp.app, BundleID=$WA_BID, Version=$WA_VER)"
else
  echo "  Installed: NO (/Applications/WhatsApp.app not found)"
fi

if pgrep -x WhatsApp >/dev/null 2>&1; then
  echo "  Running  : YES (PID $(pgrep -x WhatsApp | head -n 1))"
else
  echo "  Running  : NO"
fi

echo ""
echo "[5] Accessibility Permission & Live Probe:"
PROBE_BIN="/tmp/chatlingo_ax_probe"
if clang -fobjc-arc -arch x86_64 "$ROOT_DIR/scripts/probe_ax.m" \
  -framework Foundation -framework AppKit -framework ApplicationServices \
  -o "$PROBE_BIN" 2>/dev/null; then
  "$PROBE_BIN"
else
  echo "  Failed to compile native AX probe."
fi

echo ""
echo "[6] Translation Engines:"
SDK_PATH="$(xcrun --show-sdk-path 2>/dev/null || true)"
if [[ -n "$SDK_PATH" && -d "$SDK_PATH/System/Library/Frameworks/Translation.framework" ]]; then
  echo "  Apple Translation.framework SDK: PRESENT ($SDK_PATH)"
else
  echo "  Apple Translation.framework SDK: NOT FOUND"
fi

if command -v python3 >/dev/null 2>&1; then
  echo "  Python3: $(which python3) ($(python3 --version 2>&1))"
  ARGOS_OUT="$(python3 "$ROOT_DIR/scripts/argos_bridge.py" check 2>&1 || true)"
  echo "  Argos Translate status: $ARGOS_OUT"
else
  echo "  Python3: NOT FOUND"
fi

if curl -fsS --max-time 2 http://127.0.0.1:5000/languages >/dev/null 2>&1; then
  echo "  Local LibreTranslate (127.0.0.1:5000): REACHABLE"
else
  echo "  Local LibreTranslate (127.0.0.1:5000): NOT RUNNING (optional)"
fi
