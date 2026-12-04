#!/usr/bin/env zsh
set -euo pipefail

# build.sh: Build Leash, embed Sparkle.framework, package build/Leash.app, and sign inside-out.

ROOT_DIR="${0:A:h:h}"
cd "$ROOT_DIR"

CONFIG="${BUILD_CONFIG:-release}"
APP_NAME="Leash"
BUNDLE_ID="${LEASH_BUNDLE_ID:-io.binoio.Leash}"
BUNDLE_DIR="build/${APP_NAME}.app"
CONTENTS_DIR="${BUNDLE_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
FRAMEWORKS_DIR="${CONTENTS_DIR}/Frameworks"

VERSION="${APP_VERSION:-1.0.0}"
if [[ -z "${APP_VERSION:-}" && -f "VERSION" ]]; then
  VERSION=$(tr -d '[:space:]' < VERSION)
fi

SPARKLE_FEED_URL="${SPARKLE_FEED_URL:-https://binoio.github.io/leash/appcast.xml}"
SPARKLE_ED_PUBLIC_KEY="${SPARKLE_ED_PUBLIC_KEY:-}"
if [[ -z "$SPARKLE_ED_PUBLIC_KEY" && -f "Resources/sparkle_ed_public_key.txt" ]]; then
  SPARKLE_ED_PUBLIC_KEY=$(tr -d '[:space:]' < Resources/sparkle_ed_public_key.txt)
fi

if [[ ! -f "Resources/AppIcon.icns" ]]; then
  echo "Generating Resources/AppIcon.icns..."
  swift Scripts/generate_icon.swift
fi

echo "Building ${APP_NAME} (${CONFIG})..."
xcrun swift build -c "$CONFIG"
BIN_PATH=$(xcrun swift build -c "$CONFIG" --show-bin-path)

echo "Packaging ${BUNDLE_DIR} (v${VERSION})..."
rm -rf "$BUNDLE_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$FRAMEWORKS_DIR"

cp "${BIN_PATH}/${APP_NAME}" "${MACOS_DIR}/${APP_NAME}"
cp "Resources/AppIcon.icns" "${RESOURCES_DIR}/AppIcon.icns"

# Embed Sparkle.framework (linked via @executable_path/../Frameworks)
SPARKLE_FRAMEWORK=$(find .build -type d -name "Sparkle.framework" -path "*artifacts*" -not -path "*dSYM*" | head -1)
if [[ -z "$SPARKLE_FRAMEWORK" ]]; then
  echo "error: Sparkle.framework not found under .build; run 'swift build' first" >&2
  exit 1
fi
# ditto preserves the framework's Versions symlink structure
ditto "$SPARKLE_FRAMEWORK" "${FRAMEWORKS_DIR}/Sparkle.framework"

SPARKLE_PLIST_ENTRIES=""
if [[ -n "$SPARKLE_FEED_URL" ]]; then
  SPARKLE_PLIST_ENTRIES+="  <key>SUFeedURL</key>
  <string>${SPARKLE_FEED_URL}</string>
"
fi
if [[ -n "$SPARKLE_ED_PUBLIC_KEY" ]]; then
  SPARKLE_PLIST_ENTRIES+="  <key>SUPublicEDKey</key>
  <string>${SPARKLE_ED_PUBLIC_KEY}</string>
"
fi

cat > "${CONTENTS_DIR}/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>${APP_NAME}</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleName</key>
  <string>${APP_NAME}</string>
  <key>CFBundleDisplayName</key>
  <string>${APP_NAME}</string>
  <key>CFBundleVersion</key>
  <string>${VERSION}</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <false/>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key>
      <string>io.binoio.Leash.join</string>
      <key>CFBundleURLSchemes</key>
      <array>
        <string>leash</string>
      </array>
    </dict>
  </array>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSScreenCaptureUsageDescription</key>
  <string>Leash captures your display to stream end-to-end encrypted screen frames to authorized Collar rooms.</string>
  <key>NSAppleEventsUsageDescription</key>
  <string>Leash sends remote keyboard and pointer events from authorized Collar room owners.</string>
${SPARKLE_PLIST_ENTRIES}</dict>
</plist>
EOF

# Prefer a stable local signing identity (Developer ID / Apple Development) so macOS TCC
# remembers Screen Recording & Accessibility grants across rebuilds; fall back to ad-hoc.
SIGN_ID="${CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_ID" ]]; then
  SIGN_ID=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application|Apple Development/{print $2; exit}')
fi
if [[ -z "$SIGN_ID" ]]; then
  SIGN_ID="-"
fi

echo "Signing ${BUNDLE_DIR} inside-out with ${SIGN_ID}..."
FW="${FRAMEWORKS_DIR}/Sparkle.framework"
if [[ "$SIGN_ID" == "-" ]]; then
  codesign -f -s - "$FW/Versions/B/Autoupdate"
  codesign -f -s - "$FW/Versions/B/Updater.app"
  codesign -f -s - --preserve-metadata=entitlements "$FW/Versions/B/XPCServices/Installer.xpc"
  codesign -f -s - --preserve-metadata=entitlements "$FW/Versions/B/XPCServices/Downloader.xpc"
  codesign -f -s - "$FW"
  codesign -f -s - "$BUNDLE_DIR"
else
  codesign -f -s "$SIGN_ID" -o runtime "$FW/Versions/B/Autoupdate"
  codesign -f -s "$SIGN_ID" -o runtime "$FW/Versions/B/Updater.app"
  codesign -f -s "$SIGN_ID" -o runtime --preserve-metadata=entitlements "$FW/Versions/B/XPCServices/Installer.xpc"
  codesign -f -s "$SIGN_ID" -o runtime --preserve-metadata=entitlements "$FW/Versions/B/XPCServices/Downloader.xpc"
  codesign -f -s "$SIGN_ID" -o runtime "$FW"
  codesign -f -s "$SIGN_ID" -o runtime "$BUNDLE_DIR"
fi

echo "✓ Built ${BUNDLE_DIR}"
