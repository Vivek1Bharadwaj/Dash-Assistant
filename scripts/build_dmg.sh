#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT/dist"
STAGING_DIR="$DIST_DIR/dmg-staging"
APP_NAME="Dash.app"
APP_DIR="$DIST_DIR/$APP_NAME"
DMG_PATH="$DIST_DIR/Dash.dmg"

SWIFT_BIN_DIR="$ROOT/swift-app/.build/release"
RUST_BIN="$ROOT/rust-core/target/release/dash-core"
BREW_PREFIX="$(brew --prefix 2>/dev/null || echo /opt/homebrew)"
LLAMA_BIN="$(command -v llama-server || echo "$BREW_PREFIX/bin/llama-server")"
GGML_LIBEXEC_DIR="$BREW_PREFIX/Cellar/ggml"
if [[ ! -d "$GGML_LIBEXEC_DIR" ]]; then
  GGML_LIBEXEC_DIR="$(dirname "$LLAMA_BIN")/../Cellar/ggml"
fi

echo "==> [1/6] Building Rust Core (release)"
cargo build --release --manifest-path "$ROOT/rust-core/Cargo.toml" --offline \
  || cargo build --release --manifest-path "$ROOT/rust-core/Cargo.toml"

echo "==> [2/6] Building Swift App & Helpers (release)"
swift build --package-path "$ROOT/swift-app" -c release

echo "==> [3/6] Creating $APP_NAME bundle layout"
rm -rf "$APP_DIR" "$STAGING_DIR" "$DMG_PATH" "$DIST_DIR/Nus Companion.app" "$DIST_DIR/Nus-Companion-mac-arm64.dmg"
mkdir -p \
  "$APP_DIR/Contents/MacOS" \
  "$APP_DIR/Contents/Resources/bin/lib" \
  "$APP_DIR/Contents/Resources/python" \
  "$APP_DIR/Contents/Resources/python-backend" \
  "$APP_DIR/Contents/Resources/rules" \
  "$APP_DIR/Contents/Resources/memory"

cp "$SWIFT_BIN_DIR/Dash" "$APP_DIR/Contents/MacOS/Dash"
cp "$SWIFT_BIN_DIR/dash-hands" "$APP_DIR/Contents/Resources/bin/dash-hands"
cp "$SWIFT_BIN_DIR/dash-ocr" "$APP_DIR/Contents/Resources/bin/dash-ocr"
cp "$RUST_BIN" "$APP_DIR/Contents/Resources/bin/dash-core"
chmod +x "$APP_DIR/Contents/MacOS/Dash" "$APP_DIR/Contents/Resources/bin/"{dash-hands,dash-ocr,dash-core}

# Copy all SwiftPM resource bundles (e.g. SileroVAD_SileroVAD.bundle, swift-transformers_Hub.bundle)
for bundle_dir in "$SWIFT_BIN_DIR"/*.bundle; do
  if [[ -d "$bundle_dir" ]]; then
    cp -R "$bundle_dir" "$APP_DIR/Contents/Resources/"
  fi
done
if [[ ! -d "$APP_DIR/Contents/Resources/SileroVAD_SileroVAD.bundle" ]]; then
  echo "ERROR: SileroVAD_SileroVAD.bundle missing from build output!" >&2
  exit 1
fi

cp "$ROOT/resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
cp "$ROOT/resources/logo.png" "$APP_DIR/Contents/Resources/logo.png"
cp "$ROOT/resources/tray-icon.png" "$APP_DIR/Contents/Resources/tray-icon.png"
cp -R "$ROOT/rules/." "$APP_DIR/Contents/Resources/rules/"
cp -R "$ROOT/memory/embeddings" "$APP_DIR/Contents/Resources/memory/"

rsync -a \
  --exclude '.venv' \
  --exclude '__pycache__' \
  --exclude '.pytest_cache' \
  --exclude 'tests' \
  "$ROOT/python-backend/" "$APP_DIR/Contents/Resources/python-backend/"

echo "==> [4/6] Bundling llama-server + Metal/CPU ggml backends (relocatable rpaths)"
LIB_DIR="$APP_DIR/Contents/Resources/bin/lib"
cp -L "$LLAMA_BIN" "$APP_DIR/Contents/Resources/bin/llama-server"
chmod 755 "$APP_DIR/Contents/Resources/bin/llama-server"

# Copy ggml dynamic backends (.so plugins)
find -L "$GGML_LIBEXEC_DIR" -name "libggml-*.so" -exec cp -L {} "$LIB_DIR/" \; 2>/dev/null || \
  find -L "$BREW_PREFIX/opt/ggml/libexec" -name "libggml-*.so" -exec cp -L {} "$LIB_DIR/" \;

# Recursively collect non-system Homebrew dylibs needed by llama-server and ggml plugins
collect_deps() {
  local target="$1"
  local dep
  while IFS= read -r dep; do
    [[ -z "$dep" ]] && continue
    if [[ "$dep" == /opt/homebrew/* || "$dep" == /usr/local/opt/* || "$dep" == /usr/local/Cellar/* ]]; then
      local base
      base="$(basename "$dep")"
      if [[ ! -f "$LIB_DIR/$base" ]]; then
        cp -L "$dep" "$LIB_DIR/$base"
        chmod 755 "$LIB_DIR/$base"
        collect_deps "$LIB_DIR/$base"
      fi
    elif [[ "$dep" == @rpath/* ]]; then
      local base="${dep#@rpath/}"
      if [[ ! -f "$LIB_DIR/$base" ]]; then
        local resolved
        resolved="$(find -L "$BREW_PREFIX/opt/llama.cpp" "$BREW_PREFIX/opt/ggml" "$BREW_PREFIX/opt/openssl@4" "$BREW_PREFIX/opt/libomp" -name "$base" 2>/dev/null | head -n 1 || true)"
        if [[ -n "$resolved" && -f "$resolved" ]]; then
          cp -L "$resolved" "$LIB_DIR/$base"
          chmod 755 "$LIB_DIR/$base"
          collect_deps "$LIB_DIR/$base"
        fi
      fi
    fi
  done < <(otool -L "$target" | tail -n +2 | awk '{print $1}')
}

collect_deps "$APP_DIR/Contents/Resources/bin/llama-server"
for sofile in "$LIB_DIR"/libggml-*.so; do
  [[ -f "$sofile" ]] && collect_deps "$sofile"
done

rewrite_macho_deps() {
  local bin="$1"
  local base
  base="$(basename "$bin")"
  if [[ "$bin" == *.dylib || "$bin" == *.so ]]; then
    install_name_tool -id "@rpath/$base" "$bin" 2>/dev/null || true
    install_name_tool -add_rpath "@loader_path" "$bin" 2>/dev/null || true
  else
    install_name_tool -add_rpath "@executable_path/lib" "$bin" 2>/dev/null || true
  fi
  while IFS= read -r dep; do
    [[ -z "$dep" ]] && continue
    if [[ "$dep" == /opt/homebrew/* ]]; then
      local depbase
      depbase="$(basename "$dep")"
      install_name_tool -change "$dep" "@rpath/$depbase" "$bin"
    fi
  done < <(otool -L "$bin" | tail -n +2 | awk '{print $1}')
}

rewrite_macho_deps "$APP_DIR/Contents/Resources/bin/llama-server"
for lib in "$LIB_DIR"/*; do
  [[ -f "$lib" ]] && chmod 755 "$lib" && rewrite_macho_deps "$lib"
done

if otool -L "$APP_DIR/Contents/Resources/bin/llama-server" "$LIB_DIR"/* | grep -q "/opt/homebrew/"; then
  echo "ERROR: Unrewritten /opt/homebrew reference detected!" >&2
  otool -L "$APP_DIR/Contents/Resources/bin/llama-server" "$LIB_DIR"/* | grep "/opt/homebrew/" >&2
  exit 1
fi

echo "==> [5/6] Bundling standalone Python 3.11 + Dash dependencies"
PY_SRC="$(readlink -f "$ROOT/python-backend/.venv/bin/python" || true)"
if [[ -z "$PY_SRC" || ! -x "$PY_SRC" ]]; then
  PY_SRC="$(ls -d "$HOME/.local/share/uv/python"/cpython-3.11*-macos-aarch64-none/bin/python3.11 2>/dev/null | head -n 1 || true)"
fi
if [[ -z "$PY_SRC" || ! -x "$PY_SRC" ]]; then
  echo "ERROR: Could not locate standalone Python 3.11 runtime." >&2
  exit 1
fi
PY_HOME="$(cd "$(dirname "$PY_SRC")/.." && pwd)"
rsync -a \
  --exclude '__pycache__' \
  --exclude 'share/doc' \
  --exclude 'lib/python3.11/test' \
  --exclude 'lib/python3.11/idlelib' \
  --exclude 'lib/python3.11/tkinter' \
  "$PY_HOME/" "$APP_DIR/Contents/Resources/python/"

VENV_SITE="$ROOT/python-backend/.venv/lib/python3.11/site-packages"
if [[ -d "$VENV_SITE" ]]; then
  rsync -a \
    --exclude '__pycache__' \
    --exclude '*.pyc' \
    "$VENV_SITE/" "$APP_DIR/Contents/Resources/python/lib/python3.11/site-packages/"
fi

cat > "$APP_DIR/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>Dash</string>
  <key>CFBundleExecutable</key>
  <string>Dash</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.dash.assistant</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Dash</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>2.0.0</string>
  <key>CFBundleVersion</key>
  <string>200</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>Dash uses the microphone for WhisperKit voice commands and dictation.</string>
  <key>NSScreenCaptureUsageDescription</key>
  <string>Dash uses screen OCR when asked or during proactive guidance.</string>
  <key>NSAppleEventsUsageDescription</key>
  <string>Dash uses Apple Events to inspect frontmost apps and run confirmed automations.</string>
</dict>
</plist>
PLIST

echo "==> [6/6] Code-signing and packaging DMG"
find "$APP_DIR/Contents/Resources/bin" "$APP_DIR/Contents/Resources/python" -type f \( -name "*.dylib" -o -name "*.so" -o -perm +111 \) -print0 | \
  xargs -0 -n 1 codesign --force --sign - --timestamp=none 2>/dev/null || true
codesign --force --deep --sign - --timestamp=none "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"

mkdir -p "$STAGING_DIR"
/usr/bin/ditto "$APP_DIR" "$STAGING_DIR/$APP_NAME"
ln -s /Applications "$STAGING_DIR/Applications"
hdiutil create -volname "Dash" -srcfolder "$STAGING_DIR" -ov -format UDZO "$DMG_PATH"
rm -rf "$STAGING_DIR"

echo "==> Bundle size:"
du -sh "$APP_DIR" "$DMG_PATH"
