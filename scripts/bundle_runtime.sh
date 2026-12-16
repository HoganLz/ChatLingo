#!/usr/bin/env bash
set -euo pipefail

# Packages a self-contained, relocatable Python 3.11 + Argos Translate runtime
# into a target .app bundle so end users NEVER need Python or Homebrew installed.
#
# Usage:
#   ./scripts/bundle_runtime.sh <x86_64|arm64> <path/to/ChatLingo.app>

ARCH="${1:-}"
APP_BUNDLE="${2:-}"

if [[ -z "$ARCH" || -z "$APP_BUNDLE" ]]; then
  echo "Usage: $0 <x86_64|arm64> <path/to/ChatLingo.app>"
  exit 1
fi

case "$ARCH" in
  x86_64)
    PBS_ARCH="x86_64-apple-darwin"
    ;;
  arm64)
    PBS_ARCH="aarch64-apple-darwin"
    ;;
  *)
    echo "ERROR: Unsupported architecture: $ARCH (expected x86_64 or arm64)"
    exit 1
    ;;
esac

PBS_RELEASE="20241016"
PY_VERSION="3.11.10"
ARCHIVE_NAME="cpython-${PY_VERSION}+${PBS_RELEASE}-${PBS_ARCH}-install_only_stripped.tar.gz"
DOWNLOAD_URL="https://github.com/indygreg/python-build-standalone/releases/download/${PBS_RELEASE}/${ARCHIVE_NAME}"

CACHE_DIR="${HOME}/Library/Caches/ChatLingoBuild/runtime"
mkdir -p "$CACHE_DIR"
ARCHIVE_PATH="$CACHE_DIR/$ARCHIVE_NAME"

if [[ ! -f "$ARCHIVE_PATH" ]]; then
  echo "==> Downloading relocatable Python runtime ($ARCH)..."
  curl -fL --retry 3 "$DOWNLOAD_URL" -o "$ARCHIVE_PATH"
fi

TARGET_RUNTIME="$APP_BUNDLE/Contents/Resources/runtime"
rm -rf "$TARGET_RUNTIME"
mkdir -p "$TARGET_RUNTIME"

echo "==> Extracting standalone Python runtime into $TARGET_RUNTIME ..."
tar -xzf "$ARCHIVE_PATH" -C "$TARGET_RUNTIME" --strip-components=1

BUNDLED_PYTHON="$TARGET_RUNTIME/bin/python3"
if [[ ! -x "$BUNDLED_PYTHON" ]]; then
  echo "ERROR: Bundled python3 not found at $BUNDLED_PYTHON"
  exit 1
fi

echo "==> Installing argostranslate into isolated bundled runtime (no developer site-packages)..."
PYTHONNOUSERSITE=1 "$BUNDLED_PYTHON" -m pip install --no-cache-dir --upgrade pip
PYTHONNOUSERSITE=1 "$BUNDLED_PYTHON" -m pip install --no-cache-dir --only-binary=:all: "sentencepiece==0.2.0" "numpy<2" || true
PYTHONNOUSERSITE=1 "$BUNDLED_PYTHON" -m pip install --no-cache-dir argostranslate "numpy<2"

echo "==> Cleaning bytecode caches to minimize bundle size..."
find "$TARGET_RUNTIME" -type d -name "__pycache__" -exec rm -rf {} + 2>/dev/null || true

echo "==> Auditing bundled runtime for forbidden developer paths..."
if otool -L "$BUNDLED_PYTHON" | grep -E "(/usr/local/|/opt/homebrew/|/Users/)" >/dev/null 2>&1; then
  echo "ERROR: Bundled python3 links against developer machine libraries!"
  otool -L "$BUNDLED_PYTHON"
  exit 1
fi

echo "SUCCESS: Self-contained Python + Argos runtime bundled at $TARGET_RUNTIME ($ARCH)"
