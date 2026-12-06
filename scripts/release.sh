#!/usr/bin/env bash
# Build LanLatch in Release and package build/LanLatch-<version>-b<build>.zip (release tag v<version>-b<build>).
#
# Default (no Apple Developer account): ad-hoc signed with the hardened runtime.
# Optional: set DEVELOPER_ID (signing identity name) and NOTARY_PROFILE (a notarytool
# keychain profile) to sign with Developer ID, notarize and staple.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT="$PWD"

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "error: xcodegen not found. Install it with: brew install xcodegen" >&2
  exit 1
fi

# Every build gets the next build number (CURRENT_PROJECT_VERSION in project.yml), so each one handed out
# is distinguishable. Set NO_BUMP=1 to rebuild the current number.
if [[ "${NO_BUMP:-}" != "1" ]]; then
  BUILD_NUMBER=$(sed -nE 's/^ *CURRENT_PROJECT_VERSION: "?([0-9]+)"?/\1/p' project.yml)
  NEXT=$((BUILD_NUMBER + 1))
  sed -i '' -E "s/^( *CURRENT_PROJECT_VERSION: )\"?[0-9]+\"?/\1\"$NEXT\"/" project.yml
  echo "Build number: $NEXT"
fi

ARCHIVE="$ROOT/build/LanLatch.xcarchive"
EXPORT_DIR="$ROOT/build/export"
APP="$EXPORT_DIR/LanLatch.app"

rm -rf "$ARCHIVE" "$EXPORT_DIR"
mkdir -p "$EXPORT_DIR"

xcodegen generate
xcodebuild -project LanLatch.xcodeproj -scheme LanLatch -configuration Release \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$ROOT/build/DerivedData" \
  -archivePath "$ARCHIVE" \
  archive

# An ad-hoc archive cannot use a Developer ID export method, so copy the app out of the archive.
ditto "$ARCHIVE/Products/Applications/LanLatch.app" "$APP"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")"
# The in-app updater reads the version and build from the release tag v<version>-b<build> and picks this zip.
TAG="v$VERSION-b$BUILD"
ZIP="$ROOT/build/LanLatch-$VERSION-b$BUILD.zip"
rm -f "$ZIP"

if [[ -n "${DEVELOPER_ID:-}" && -n "${NOTARY_PROFILE:-}" ]]; then
  codesign --force --options runtime --timestamp --entitlements "$ROOT/App/LanLatch.entitlements" --sign "$DEVELOPER_ID" "$APP"
  codesign --verify --strict "$APP"
  ditto -c -k --keepParent "$APP" "$ZIP"
  xcrun notarytool submit "$ZIP" --wait --keychain-profile "$NOTARY_PROFILE"
  xcrun stapler staple "$APP"
  # Re-zip so the archive contains the stapled ticket.
  rm -f "$ZIP"
  ditto -c -k --keepParent "$APP" "$ZIP"
else
  echo "warning: DEVELOPER_ID and NOTARY_PROFILE are not both set; producing an ad-hoc signed, NOT notarized build." >&2
  echo "warning: users will need right-click > Open the first time." >&2
  # Xcode drops the hardened runtime for the ad-hoc identity, so re-sign with it.
  codesign --force --options runtime --entitlements "$ROOT/App/LanLatch.entitlements" --sign - "$APP"
  codesign --verify --strict "$APP"
  ditto -c -k --keepParent "$APP" "$ZIP"
fi

SIGNATURE_INFO="$(codesign -dv "$APP" 2>&1)"
if ! grep -Eq 'flags=0x[0-9a-f]+\([^)]*runtime[^)]*\)' <<<"$SIGNATURE_INFO"; then
  echo "error: hardened runtime flag missing from $APP" >&2
  exit 1
fi

echo
echo "Built: $ZIP"
echo "SHA-256: $(shasum -a 256 "$ZIP" | awk '{print $1}')"
echo "Tag: $TAG"

# PUBLISH=1 posts the zip as a GitHub release (needs the gh CLI, signed in, and the commit pushed).
if [[ "${PUBLISH:-}" == "1" ]]; then
  gh release create "$TAG" "$ZIP" --title "LanLatch $VERSION (build $BUILD)" \
    --notes-file "${NOTES_FILE:-/dev/null}" --target "$(git rev-parse HEAD)"
fi
