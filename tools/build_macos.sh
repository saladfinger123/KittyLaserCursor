#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="$(sed -n 's/^[[:space:]]*version:[[:space:]]*"\([^"]*\)".*/\1/p' package.blood | head -n 1)"
if [ -z "$VERSION" ]; then
  echo "Failed to parse version from package.blood" >&2
  exit 1
fi

ARCH="$(uname -m)"
if [ "$ARCH" = "arm64" ]; then
  ARCH_TAG="arm64"
else
  ARCH_TAG="x64"
fi

echo "=== Building KittyLaserCursor v${VERSION} for macOS (${ARCH_TAG}) ==="

blood check
blood test --release --timeout 120
blood lint

DIST="$ROOT/dist"
STAGE="$DIST/macos"
APP="$STAGE/KittyLaserCursor.app"
rm -rf "$STAGE"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

BIN="$APP/Contents/MacOS/KittyLaserCursor"
blood build --release -o "$BIN"
chmod +x "$BIN"

echo "=== Verifying Mach-O binary and dynamic libraries ==="
file "$BIN"
otool -L "$BIN"
if otool -L "$BIN" | tail -n +2 | awk '{print $1}' | grep -Ev '^(/System/Library/|/usr/lib/)'; then
  echo "ERROR: Found non-system dylib dependency!" >&2
  exit 1
fi

# Build AppIcon.icns from Assets/AppIcon.png
ICONSET="$STAGE/AppIcon.iconset"
mkdir -p "$ICONSET"
for sz in 16 32 128 256 512; do
  sips -z "$sz" "$sz" "$ROOT/Assets/AppIcon.png" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
  sz2=$((sz * 2))
  sips -z "$sz2" "$sz2" "$ROOT/Assets/AppIcon.png" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/Assets/AppIcon.png" "$APP/Contents/Resources/AppIcon.png"
rm -rf "$ICONSET"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleExecutable</key>
  <string>KittyLaserCursor</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.saladfinger123.KittyLaserCursor</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>KittyLaserCursor</string>
  <key>CFBundleDisplayName</key>
  <string>KittyLaserCursor</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key>
  <string>15.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
EOF

codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"

echo "=== Smoke test (--restore) ==="
"$BIN" --restore

echo "=== Live CoreGraphics benchmark (--benchmark) ==="
rm -f benchmark.txt
"$BIN" --benchmark
if [ -f benchmark.txt ]; then
  cat benchmark.txt
  rm -f benchmark.txt
fi

# Package .zip
ZIP_PATH="$DIST/KittyLaserCursor-macOS-${ARCH_TAG}.zip"
rm -f "$ZIP_PATH"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP_PATH"

# Package .dmg installer with Applications symlink
DMG_SRC="$STAGE/dmg-root"
mkdir -p "$DMG_SRC"
cp -R "$APP" "$DMG_SRC/"
ln -s /Applications "$DMG_SRC/Applications"
cp "$ROOT/README.md" "$DMG_SRC/README.md"
cp "$ROOT/LICENSE" "$DMG_SRC/LICENSE"

DMG_PATH="$DIST/KittyLaserCursor-${VERSION}-macOS-${ARCH_TAG}.dmg"
rm -f "$DMG_PATH"
hdiutil create -volname "KittyLaserCursor ${VERSION}" -srcfolder "$DMG_SRC" -ov -format UDZO "$DMG_PATH"

rm -rf "$STAGE"

(
  cd "$DIST"
  shasum -a 256 "KittyLaserCursor-${VERSION}-macOS-${ARCH_TAG}.dmg" "KittyLaserCursor-macOS-${ARCH_TAG}.zip" > SHA256SUMS-macos.txt
)
echo "=== macOS Build Complete ==="
ls -lh "$DMG_PATH" "$ZIP_PATH"
cat "$DIST/SHA256SUMS-macos.txt"
