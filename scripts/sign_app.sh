#!/usr/bin/env bash
set -euo pipefail

# Unified macOS code-signing helper for ChatLingo.
#
# Usage:
#   ./scripts/sign_app.sh <path/to/ChatLingo.app> <dev|release>
#
# Modes:
#   dev     : Uses CODESIGN_IDENTITY if set, else LOCAL_SIGN_IDENTITY ("ChatLingo Local Dev"),
#             falling back to Ad-hoc ONLY with an explicit warning if no local cert exists.
#   release : STRICTLY requires a valid "Developer ID Application:" certificate in CODESIGN_IDENTITY.
#             Never silently falls back to Ad-hoc or local self-signed certificates.

APP_BUNDLE="${1:-}"
MODE="${2:-dev}"
EXPECTED_BUNDLE_ID="com.chatlingo.macos"
LOCAL_IDENTITY="${LOCAL_SIGN_IDENTITY:-ChatLingo Local Dev}"

if [[ -z "$APP_BUNDLE" || ! -d "$APP_BUNDLE" ]]; then
  echo "ERROR: App bundle not found: $APP_BUNDLE"
  exit 1
fi

ACTUAL_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || echo '')"
if [[ "$ACTUAL_BUNDLE_ID" != "$EXPECTED_BUNDLE_ID" ]]; then
  echo "ERROR: Bundle ID mismatch! Expected '$EXPECTED_BUNDLE_ID', got '$ACTUAL_BUNDLE_ID'."
  exit 1
fi

IDENTITY=""
SIGN_FLAGS=(--force)
SIGN_LABEL=""

if [[ "$MODE" == "release" ]]; then
  REQ_ID="${CODESIGN_IDENTITY:-}"
  if [[ -z "$REQ_ID" ]]; then
    echo "ERROR: 正式发布必须设置 CODESIGN_IDENTITY=\"Developer ID Application: ...\"。"
    echo "       正式发布不允许静默回退到 Ad-hoc 或本地自签名证书，无法制作正式公证包。"
    exit 1
  fi
  if [[ "$REQ_ID" != Developer\ ID\ Application:* ]]; then
    echo "ERROR: 正式发布仅允许使用 'Developer ID Application:' 证书（当前传入: $REQ_ID）。"
    exit 1
  fi
  if ! security find-identity -v -p codesigning | grep -F "$REQ_ID" >/dev/null 2>&1; then
    echo "ERROR: 钥匙串中未找到有效的 Developer ID 证书: $REQ_ID"
    echo "       无法制作正式签名与公证包。"
    exit 1
  fi
  IDENTITY="$REQ_ID"
  SIGN_FLAGS+=(--options runtime --timestamp)
  SIGN_LABEL="DEVELOPER-ID-RELEASE ($IDENTITY)"
elif [[ "$MODE" == "dev" ]]; then
  if [[ -n "${CODESIGN_IDENTITY:-}" ]] && security find-identity -v -p codesigning | grep -F "$CODESIGN_IDENTITY" >/dev/null 2>&1; then
    IDENTITY="$CODESIGN_IDENTITY"
    SIGN_FLAGS+=(--options runtime --timestamp)
    SIGN_LABEL="CUSTOM-IDENTITY ($IDENTITY)"
  elif security find-identity -v -p codesigning | grep -F "$LOCAL_IDENTITY" >/dev/null 2>&1; then
    IDENTITY="$LOCAL_IDENTITY"
    SIGN_LABEL="LOCAL-DEV-SELF-SIGNED ($IDENTITY)"
  else
    IDENTITY="-"
    SIGN_LABEL="AD-HOC-FALLBACK (警告: 每次编译 CDHash 变化，会导致 TCC 辅助功能权限失效)"
    echo "WARNING: 未找到本地签名证书 '$LOCAL_IDENTITY'，降级为 Ad-hoc 签名。"
    echo "         建议运行 ./scripts/setup_local_signing.sh 创建固定本地证书。"
  fi
else
  echo "ERROR: Unknown signing mode '$MODE' (expected 'dev' or 'release')"
  exit 1
fi

echo "==> Signing $APP_BUNDLE [$SIGN_LABEL]..."
codesign "${SIGN_FLAGS[@]}" --sign "$IDENTITY" "$APP_BUNDLE"

echo "==> Verifying signature (codesign --verify --verbose=2)..."
codesign --verify --verbose=2 "$APP_BUNDLE"

echo "==> Signature summary:"
codesign -dv --verbose=2 "$APP_BUNDLE" 2>&1 | grep -E "Identifier=|Authority=|TeamIdentifier=|CDHash=|Signature=" || true
echo "==> Designated Requirement:"
codesign -d -r- "$APP_BUNDLE" 2>&1 | grep -E "designated =>" || true
