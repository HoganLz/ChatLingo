#!/usr/bin/env bash
set -euo pipefail

# Builds commercial-grade distributable artifacts for ChatLingo:
#   dist/ChatLingo.app                (Universal 2)
#   dist/ChatLingo-Intel.dmg          (x86_64)
#   dist/ChatLingo-AppleSilicon.dmg   (arm64)
#   dist/ChatLingo-Universal.dmg      (Universal 2)
#   dist/ChatLingo-Checksums.txt      (SHA-256)
#
# Environment variables (optional for production signing & notarization):
#   CODESIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)"
#   NOTARY_PROFILE="ChatLingoNotary"   (configured via `xcrun notarytool store-credentials`)
#   BUNDLE_PYTHON_RUNTIME="1"          (set to 1 to embed standalone Python + Argos runtime)

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
STAGE_DIR="$ROOT_DIR/.build/release-stage"

echo "=================================================="
echo "ChatLingo Standalone Release Builder"
echo "=================================================="

# 1. Toolchain health gate (never fake a build)
if [[ -f "/Library/Developer/CommandLineTools/usr/include/swift/module.modulemap" && -f "/Library/Developer/CommandLineTools/usr/include/swift/bridging.modulemap" ]]; then
  echo "ERROR: Cannot compile Swift due to conflicting CommandLineTools SwiftBridging modulemaps."
  echo "Fix: sudo rm -f /Library/Developer/CommandLineTools/usr/include/swift/module.modulemap"
  echo "Or install full Xcode / reinstall CommandLineTools."
  exit 1
fi

# 2. Enforce strict code signing policy BEFORE touching dist/ or compiling
#    (NEVER silently fall back to Ad-hoc or local dev cert; NEVER overwrite existing dist/ on failure)
SIGN_MODE="release"
if [[ "${ALLOW_LOCAL_DEV_DMG:-0}" == "1" ]]; then
  SIGN_MODE="dev"
  echo "==> WARNING: ALLOW_LOCAL_DEV_DMG=1 enabled — building LOCAL-DEV-SELF-SIGNED DMGs (NOT for public release or notarization)."
else
  if [[ -z "${CODESIGN_IDENTITY:-}" ]]; then
    echo "ERROR: 正式发布必须配置 CODESIGN_IDENTITY=\"Developer ID Application: ...\"。"
    echo "       未配置 Developer ID 证书时不能制作正式公证包（不会静默回退到 Ad-hoc 或本地自签名）。"
    echo "       如需生成本地测试用未公证 DMG，请显式设置 ALLOW_LOCAL_DEV_DMG=1。"
    exit 1
  fi
  if [[ "$CODESIGN_IDENTITY" != "Developer ID Application:"* ]]; then
    echo "ERROR: 正式发布仅允许使用 Apple Developer ID Application 证书，当前传入：$CODESIGN_IDENTITY"
    echo "       本地自签名证书仅用于开发，禁止用于正式发布包。"
    exit 1
  fi
fi

IS_PROD_SIGNED="0"
if [[ "$SIGN_MODE" == "release" ]]; then
  IS_PROD_SIGNED="1"
fi

cd "$ROOT_DIR"
rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR" "$STAGE_DIR/out"

# 3. Build x86_64 and arm64 binaries
echo "==> Building x86_64 binary..."
swift build -c release --arch x86_64 --product ChatLingo
BIN_X64="$(swift build -c release --arch x86_64 --show-bin-path)/ChatLingo"

echo "==> Building arm64 binary..."
swift build -c release --arch arm64 --product ChatLingo
BIN_ARM64="$(swift build -c release --arch arm64 --show-bin-path)/ChatLingo"

echo "==> Creating Universal 2 binary with lipo..."
BIN_UNIVERSAL="$STAGE_DIR/ChatLingo-universal"
lipo -create "$BIN_X64" "$BIN_ARM64" -output "$BIN_UNIVERSAL"
lipo -info "$BIN_UNIVERSAL"

assemble_app() {
  local binary_path="$1"
  local arch_label="$2"
  local out_app="$3"

  rm -rf "$out_app"
  mkdir -p "$out_app/Contents/MacOS" "$out_app/Contents/Resources"
  cp "$binary_path" "$out_app/Contents/MacOS/ChatLingo"
  cp "$ROOT_DIR/Resources/Info.plist" "$out_app/Contents/Info.plist"
  cp "$ROOT_DIR/scripts/argos_bridge.py" "$out_app/Contents/Resources/argos_bridge.py"
  for icon_asset in AppIcon.icns AppIcon-1024.png MenuBarIconTemplate.png MenuBarIconTemplate@2x.png; do
    if [[ -f "$ROOT_DIR/Resources/$icon_asset" ]]; then
      cp "$ROOT_DIR/Resources/$icon_asset" "$out_app/Contents/Resources/$icon_asset"
    fi
  done
  chmod +x "$out_app/Contents/MacOS/ChatLingo" "$out_app/Contents/Resources/argos_bridge.py"

  if [[ "${BUNDLE_PYTHON_RUNTIME:-0}" == "1" ]]; then
    if [[ "$arch_label" == "x86_64" || "$arch_label" == "arm64" ]]; then
      "$ROOT_DIR/scripts/bundle_runtime.sh" "$arch_label" "$out_app"
    else
      "$ROOT_DIR/scripts/bundle_runtime.sh" "$(uname -m)" "$out_app"
    fi
  fi

  "$ROOT_DIR/scripts/sign_app.sh" "$out_app" "$SIGN_MODE"
}

create_dmg() {
  local app_path="$1"
  local dmg_path="$2"
  local vol_name="$3"

  local dmg_stage="$STAGE_DIR/dmg-$vol_name"
  rm -rf "$dmg_stage"
  mkdir -p "$dmg_stage"
  cp -R "$app_path" "$dmg_stage/ChatLingo.app"
  ln -s /Applications "$dmg_stage/Applications"

  cat << 'EOF' > "$dmg_stage/UNINSTALL.txt"
ChatLingo 卸载说明
==================
1. 退出菜单栏中的 ChatLingo。
2. 将 /Applications/ChatLingo.app 移至废纸篓。
3. 如需清理本地模型缓存与配置，执行：
   rm -rf ~/Library/Application\ Support/ChatLingo
   rm -f ~/Library/Preferences/com.chatlingo.macos.plist
EOF

  hdiutil create -volname "$vol_name" -srcfolder "$dmg_stage" -ov -format UDZO "$dmg_path"

  if [[ "$IS_PROD_SIGNED" == "1" ]]; then
    codesign --force --timestamp --sign "$CODESIGN_IDENTITY" "$dmg_path"
    if [[ -n "${NOTARY_PROFILE:-}" ]]; then
      echo "==> Submitting $dmg_path to Apple Notarization..."
      xcrun notarytool submit "$dmg_path" --keychain-profile "$NOTARY_PROFILE" --wait
      xcrun stapler staple "$dmg_path"
    fi
  fi
}

# 4. Assemble apps and DMGs inside stage first (never touch dist/ until all checks pass)
APP_INTEL="$STAGE_DIR/Intel/ChatLingo.app"
APP_ARM64="$STAGE_DIR/AppleSilicon/ChatLingo.app"
APP_UNIVERSAL="$STAGE_DIR/out/ChatLingo.app"

assemble_app "$BIN_X64" "x86_64" "$APP_INTEL"
assemble_app "$BIN_ARM64" "arm64" "$APP_ARM64"
assemble_app "$BIN_UNIVERSAL" "universal" "$APP_UNIVERSAL"

create_dmg "$APP_INTEL" "$STAGE_DIR/out/ChatLingo-Intel.dmg" "ChatLingo-Intel"
create_dmg "$APP_ARM64" "$STAGE_DIR/out/ChatLingo-AppleSilicon.dmg" "ChatLingo-AppleSilicon"
create_dmg "$APP_UNIVERSAL" "$STAGE_DIR/out/ChatLingo-Universal.dmg" "ChatLingo-Universal"

# 5. Generate SHA-256 Checksums
echo "==> Generating ChatLingo-Checksums.txt ..."
(
  cd "$STAGE_DIR/out"
  shasum -a 256 ChatLingo-Intel.dmg ChatLingo-AppleSilicon.dmg ChatLingo-Universal.dmg > ChatLingo-Checksums.txt
)

# 6. Run mandatory bundle audit before publishing to dist/
"$ROOT_DIR/scripts/audit_bundle.sh" "$APP_UNIVERSAL"

# 7. Atomically publish staged release artifacts to dist/
mkdir -p "$DIST_DIR"
rm -rf "$DIST_DIR/ChatLingo.app" \
       "$DIST_DIR/ChatLingo-Intel.dmg" \
       "$DIST_DIR/ChatLingo-AppleSilicon.dmg" \
       "$DIST_DIR/ChatLingo-Universal.dmg" \
       "$DIST_DIR/ChatLingo-Checksums.txt"
mv "$STAGE_DIR/out/"* "$DIST_DIR/"

echo "=================================================="
echo "Release build completed in $DIST_DIR"
if [[ "$IS_PROD_SIGNED" == "0" ]]; then
  echo "NOTICE: Artifacts are LOCAL-DEV-SELF-SIGNED (NOT Developer ID signed, NOT notarized)."
fi
echo "=================================================="
