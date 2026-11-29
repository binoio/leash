#!/usr/bin/env zsh
set -euo pipefail

# notarize.sh: Developer ID sign, notarize via notarytool, staple, and package DMG.
# Required env vars:
#   CODESIGN_IDENTITY   e.g. "Developer ID Application: Your Name (TEAMID)"
#   NOTARY_PROFILE      keychain profile created via `xcrun notarytool store-credentials`

ROOT_DIR="${0:A:h:h}"
cd "$ROOT_DIR"

: "${CODESIGN_IDENTITY:?Set CODESIGN_IDENTITY to your Developer ID Application certificate}"
: "${NOTARY_PROFILE:?Set NOTARY_PROFILE to your xcrun notarytool keychain profile}"

VERSION=$(tr -d '[:space:]' < VERSION)
APP_PATH="build/Leash.app"
ZIP_PATH="build/Leash-${VERSION}.zip"
DMG_PATH="build/Leash-${VERSION}.dmg"

BUILD_CONFIG=release CODESIGN_IDENTITY="$CODESIGN_IDENTITY" ./Scripts/build.sh

echo "Signing ${APP_PATH} with hardened runtime..."
codesign --force --deep --timestamp --options runtime --sign "$CODESIGN_IDENTITY" "$APP_PATH"
codesign --verify --deep --strict --verbose=2 "$APP_PATH"

echo "Submitting ${ZIP_PATH} for notarization..."
rm -f "$ZIP_PATH" "$DMG_PATH"
ditto -c -k --keepParent "$APP_PATH" "$ZIP_PATH"
xcrun notarytool submit "$ZIP_PATH" --keychain-profile "$NOTARY_PROFILE" --wait

echo "Stapling notarization ticket..."
xcrun stapler staple "$APP_PATH"
spctl --assess --type execute --verbose=2 "$APP_PATH"

echo "Creating ${DMG_PATH}..."
hdiutil create -volname "Leash ${VERSION}" -srcfolder "$APP_PATH" -ov -format UDZO "$DMG_PATH"
codesign --force --timestamp --sign "$CODESIGN_IDENTITY" "$DMG_PATH"

echo "✓ Notarized release ready: ${DMG_PATH}"
