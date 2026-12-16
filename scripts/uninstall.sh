#!/usr/bin/env bash
set -euo pipefail

echo "==> Uninstalling ChatLingo..."
osascript -e 'tell application "ChatLingo" to quit' 2>/dev/null || true
rm -rf /Applications/ChatLingo.app
rm -rf "$HOME/Library/Application Support/ChatLingo"
rm -f "$HOME/Library/Preferences/com.chatlingo.macos.plist"
security delete-generic-password -s "com.chatlingo.macos" -a "libretranslate_api_key" 2>/dev/null || true
echo "SUCCESS: ChatLingo and its local models/preferences have been removed."
