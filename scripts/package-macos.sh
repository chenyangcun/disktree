#!/bin/zsh
# Package DiskTree for macOS: builds the Blood binary, generates AppIcon.icns,
# assembles build/DiskTree.app, signs it, and creates build/DiskTree.dmg.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=$(awk -F'"' '/^[[:space:]]*version[[:space:]]*:/{print $2; exit}' app/package.blood)
: "${VERSION:?could not read version from app/package.blood}"
MIN_MACOS="15.0"
APP_NAME="DiskTree"
BUNDLE_ID="io.disktree.app"

BUILD_DIR="build"
APP="$BUILD_DIR/$APP_NAME.app"
DMG="$BUILD_DIR/$APP_NAME-$VERSION-arm64.dmg"
ZIP="$BUILD_DIR/$APP_NAME-$VERSION-arm64.zip"
ICONSET="$BUILD_DIR/AppIcon.iconset"
ICON_PNG="$BUILD_DIR/icon-1024.png"

mkdir -p "$BUILD_DIR"

echo "==> Building disktree.main ($VERSION)"
blood build disktree.main -o "$BUILD_DIR/disktree-bin"

echo "==> Generating AppIcon.icns"
rm -rf "$ICONSET" "$ICON_PNG"
mkdir -p "$ICONSET"
if [[ -f "assets/AppIcon-1024.png" ]]; then
    cp "assets/AppIcon-1024.png" "$ICON_PNG"
else
    python3 scripts/gen_icon.py "$ICON_PNG"
fi
for sz in 16 32 128 256 512; do
    sips -z "$sz" "$sz" "$ICON_PNG" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
    dbl=$((sz * 2))
    sips -z "$dbl" "$dbl" "$ICON_PNG" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$BUILD_DIR/AppIcon.icns"
rm -rf "$ICONSET" "$ICON_PNG"

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD_DIR/disktree-bin" "$APP/Contents/MacOS/$APP_NAME"
chmod +x "$APP/Contents/MacOS/$APP_NAME"
cp "$BUILD_DIR/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
echo -n 'APPL????' > "$APP/Contents/PkgInfo"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$APP_NAME</string>
    <key>CFBundleDisplayName</key><string>$APP_NAME</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleExecutable</key><string>$APP_NAME</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>LSMinimumSystemVersion</key><string>$MIN_MACOS</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
</dict>
</plist>
EOF

echo "==> Signing $APP"
IDS=$(security find-identity -v -p codesigning 2>/dev/null || true)
IDENTITY=$(awk -F'"' '/Developer ID Application/{print $2; exit}' <<<"$IDS")
if [[ -n "$IDENTITY" ]]; then
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
    SIGN_MODE="Developer ID ($IDENTITY)"
else
    IDENTITY=$(awk -F'"' '/Apple Development/{print $2; exit}' <<<"$IDS")
    if [[ -n "$IDENTITY" ]]; then
        codesign --force --sign "$IDENTITY" "$APP"
        SIGN_MODE="Apple Development ($IDENTITY)"
    else
        codesign --force --sign - "$APP"
        SIGN_MODE="ad-hoc (unnotarized)"
    fi
fi
codesign --verify --deep --strict "$APP"

echo "==> Creating $DMG"
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG" "$ZIP"
hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO -quiet "$DMG"
ditto -c -k --keepParent "$APP" "$ZIP"

shasum -a 256 "$DMG" "$ZIP" > "$BUILD_DIR/SHA256SUMS.txt"
rm -f "$BUILD_DIR/disktree-bin" "$BUILD_DIR/AppIcon.icns"

echo "==> Done ($SIGN_MODE)"
ls -lh "$DMG" "$ZIP"
cat "$BUILD_DIR/SHA256SUMS.txt"
