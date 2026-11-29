#!/usr/bin/env zsh
#
# release.sh: Build, inside-out Developer ID sign, notarize (App Store Connect API),
# EdDSA-sign with Sparkle, publish a GitHub Release, and push docs/appcast.xml
# for GitOps GitHub Pages deployment.
#
# One-time setup:
#   1. Store notarytool credentials:
#        xcrun notarytool store-credentials leash-notary \
#          --key AuthKey_XXXX.p8 --key-id XXXX --issuer <issuer-uuid>
#   2. Generate Sparkle EdDSA key pair in login Keychain:
#        $(find .build/artifacts -type d -name bin -path "*parkle*" | head -1)/generate_keys --account Leash
#      Save the printed public key to Resources/sparkle_ed_public_key.txt (or pass SPARKLE_ED_PUBLIC_KEY).
#   3. Authenticate GitHub CLI: gh auth login

set -euo pipefail

REPO_ROOT="${0:A:h:h}"
cd "$REPO_ROOT"

REPO="${LEASH_REPO:-binoio/leash}"
NOTARY_PROFILE="${LEASH_NOTARY_PROFILE:-leash-notary}"
SPARKLE_ACCOUNT="${LEASH_SPARKLE_ACCOUNT:-Leash}"
IDENTITY="${LEASH_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application/{print $2; exit}')}"

VERSION=$(tr -d '[:space:]' < VERSION)
TAG="v${VERSION}"
APP="build/Leash.app"
FRAMEWORK="$APP/Contents/Frameworks/Sparkle.framework"
ZIP="build/Leash-${VERSION}.zip"
NOTES_MD="ReleaseNotes/Leash-${VERSION}.md"
NOTES_HTML="ReleaseNotes/Leash-${VERSION}.html"

echo "==> Preflight for Leash ${VERSION} (${REPO})"
[[ -z "$(git status --porcelain)" ]] || { echo "error: working tree not clean" >&2; exit 1; }
if git rev-parse "$TAG" >/dev/null 2>&1; then
  echo "error: tag $TAG already exists" >&2; exit 1
fi
LATEST_TAG=$(git tag -l 'v*' | sort -V | tail -1)
if [[ -n "$LATEST_TAG" && "$(print -l "$LATEST_TAG" "$TAG" | sort -V | tail -1)" != "$TAG" ]]; then
  echo "error: VERSION ($VERSION) is not newer than latest tag ($LATEST_TAG)" >&2; exit 1
fi
[[ -f "$NOTES_MD" ]] || { echo "error: $NOTES_MD missing" >&2; exit 1; }
[[ -f "$NOTES_HTML" ]] || { echo "error: $NOTES_HTML missing" >&2; exit 1; }
[[ -n "$IDENTITY" ]] || { echo "error: no Developer ID Application signing identity found" >&2; exit 1; }
gh auth status >/dev/null 2>&1 || { echo "error: gh not authenticated" >&2; exit 1; }

echo "==> Testing & building"
./Scripts/test.sh
CODESIGN_IDENTITY="$IDENTITY" APP_VERSION="$VERSION" ./Scripts/build.sh

SPARKLE_BIN=$(find .build/artifacts -type d -name bin -path "*parkle*" | head -1)
[[ -n "$SPARKLE_BIN" ]] || { echo "error: Sparkle tools not found under .build/artifacts" >&2; exit 1; }

echo "==> Verifying bundle"
PLIST="$APP/Contents/Info.plist"
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$PLIST")" == "io.binoio.Leash" ]] || { echo "error: wrong bundle id" >&2; exit 1; }
[[ "$(/usr/libexec/PlistBuddy -c 'Print SUFeedURL' "$PLIST")" == https://* ]] || { echo "error: SUFeedURL missing or not https" >&2; exit 1; }
[[ -n "$(/usr/libexec/PlistBuddy -c 'Print SUPublicEDKey' "$PLIST" 2>/dev/null || true)" ]] || {
  echo "error: SUPublicEDKey missing (set SPARKLE_ED_PUBLIC_KEY or Resources/sparkle_ed_public_key.txt)" >&2
  exit 1
}
if /usr/libexec/PlistBuddy -c 'Print SUEnableAutomaticChecks' "$PLIST" >/dev/null 2>&1; then
  echo "error: SUEnableAutomaticChecks must not be set (breaks Sparkle first-run prompt)" >&2; exit 1
fi
[[ -d "$FRAMEWORK" ]] || { echo "error: Sparkle.framework not embedded" >&2; exit 1; }
otool -l "$APP/Contents/MacOS/Leash" | grep -q "@executable_path/../Frameworks" || { echo "error: Frameworks rpath missing" >&2; exit 1; }
codesign --verify --deep --strict "$APP"

echo "==> Notarizing via App Store Connect API"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$APP"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

echo "==> Generating Sparkle appcast"
WORK="build/appcast-work"
rm -rf "$WORK"
mkdir -p "$WORK"
cp "$ZIP" "$WORK/"
cp "$NOTES_HTML" "$WORK/Leash-${VERSION}.html"
"$SPARKLE_BIN/generate_appcast" \
  --account "$SPARKLE_ACCOUNT" \
  --download-url-prefix "https://github.com/${REPO}/releases/download/${TAG}/" \
  --embed-release-notes \
  -o docs/appcast.xml "$WORK"
rm -rf "$WORK"

echo "==> Publishing GitHub Release & updating GitOps appcast"
git tag "$TAG"
git push origin "$TAG"
gh release create "$TAG" "$ZIP" --repo "$REPO" --title "Leash ${VERSION}" --notes-file "$NOTES_MD"

git add docs/appcast.xml
git commit -m "Release Leash ${VERSION}"
git push origin main

echo "✓ Released Leash ${VERSION} (${REPO})"
