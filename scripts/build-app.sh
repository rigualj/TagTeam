#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/TagTeam.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
VERSION="${VERSION:-1.0.0}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
UNIVERSAL="${UNIVERSAL:-1}"

ARCH_FLAGS=()
if [[ "$UNIVERSAL" == "1" ]]; then
    ARCH_FLAGS=(--arch arm64 --arch x86_64)
    echo "Building TagTeam v$VERSION (Universal: Apple Silicon + Intel)..."
else
    echo "Building TagTeam v$VERSION (native arch)..."
fi

if ! swift build -c release ${SWIFT_BUILD_FLAGS:-} "${ARCH_FLAGS[@]}" --package-path "$ROOT_DIR"; then
    if [[ "$UNIVERSAL" == "1" ]]; then
        echo "Universal build failed on this SDK; falling back to native architecture..."
        ARCH_FLAGS=()
        swift build -c release ${SWIFT_BUILD_FLAGS:-} --package-path "$ROOT_DIR"
    else
        exit 1
    fi
fi

BIN_DIR="$(swift build -c release ${SWIFT_BUILD_FLAGS:-} "${ARCH_FLAGS[@]}" --show-bin-path --package-path "$ROOT_DIR")"

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_DIR/TagTeamApp" "$MACOS_DIR/TagTeam"
chmod +x "$MACOS_DIR/TagTeam"

cp "$BIN_DIR/tagteam" "$DIST_DIR/tagteam"
chmod +x "$DIST_DIR/tagteam"

echo "Architectures:"
lipo -info "$MACOS_DIR/TagTeam" || true

swift "$ROOT_DIR/scripts/generate-icon.swift" "$RESOURCES_DIR/AppIcon.icns"

cat > "$CONTENTS_DIR/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>TagTeam</string>
    <key>CFBundleExecutable</key>
    <string>TagTeam</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.tagteam.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>TagTeam</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD_NUMBER</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Folder</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.folder</string>
                <string>public.jpeg</string>
                <string>public.heic</string>
                <string>public.png</string>
                <string>public.tiff</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
EOF

codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true

ZIP_PATH="$DIST_DIR/TagTeam-v$VERSION-macOS.zip"
rm -f "$ZIP_PATH"
(cd "$DIST_DIR" && ditto -c -k --sequesterRsrc --keepParent TagTeam.app "$ZIP_PATH")
(cd "$DIST_DIR" && zip -q "$ZIP_PATH" tagteam)

DMG_STAGING="$DIST_DIR/dmg-staging"
DMG_PATH="$DIST_DIR/TagTeam-v$VERSION-macOS.dmg"
rm -rf "$DMG_STAGING" "$DMG_PATH"
mkdir -p "$DMG_STAGING"
cp -R "$APP_BUNDLE" "$DMG_STAGING/"
cp "$DIST_DIR/tagteam" "$DMG_STAGING/tagteam"
ln -s /Applications "$DMG_STAGING/Applications"
if hdiutil create -volname "TagTeam $VERSION" -srcfolder "$DMG_STAGING" -ov -format UDZO "$DMG_PATH" >/dev/null 2>&1; then
    DMG_STATUS="$DMG_PATH"
else
    DMG_STATUS="(skipped in sandbox; run scripts/build-app.sh locally to build DMG)"
fi
rm -rf "$DMG_STAGING"

echo ""
echo "Build & packaging complete!"
echo "  macOS App : $APP_BUNDLE"
echo "  CLI Tool  : $DIST_DIR/tagteam"
echo "  DMG       : $DMG_STATUS"
echo "  ZIP       : $ZIP_PATH"
echo ""
echo "Install:"
echo "  cp -R \"$APP_BUNDLE\" /Applications/"
echo "  cp \"$DIST_DIR/tagteam\" /opt/homebrew/bin/tagteam"
