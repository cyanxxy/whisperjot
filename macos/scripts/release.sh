#!/bin/bash
# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Packages the notarized app for Homebrew and macOS Installer.
# Xcode can cloud-sign the app. Only a local Developer ID can sign the DMG.
#
#   scripts/release.sh
#
# The default team must match DEVELOPMENT_TEAM in project.yml. Changing it
# with JOT_TEAM_ID invalidates existing accessibility and microphone grants.
# See docs/RELEASING.md for signing setup and the local-only DMG suffixes.
#
# For a local-only build (yours, this machine, never shared):
#   JOT_ALLOW_UNNOTARIZED=1 scripts/release.sh
#
# For a release that can update itself (docs/RELEASING.md, "Updates"):
#   JOT_UPDATE_FEED_URL=https://…/appcast.xml JOT_UPDATE_PUBLIC_KEY=… scripts/release.sh
# Without both, the app is built with no updater at all, as it always was.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=$(grep -m1 'MARKETING_VERSION' project.yml | awk '{print $2}' | tr -d '"')
OUTPUT_DIR="build/release"
BUILD_DIR="$OUTPUT_DIR/work-$VERSION"
APP_NAME="WhisperJot"
NOTARY_PROFILE="${JOT_NOTARY_PROFILE:-jot-notary}"
FEED_URL="${JOT_UPDATE_FEED_URL:-}"
UPDATE_KEY="${JOT_UPDATE_PUBLIC_KEY:-}"
# Both or neither. A feed without the key is a release that cannot check its
# own updates: Sparkle answers that with an alert on every user's screen.
if { [ -n "$FEED_URL" ] && [ -z "$UPDATE_KEY" ]; } || { [ -z "$FEED_URL" ] && [ -n "$UPDATE_KEY" ]; }; then
  echo "error: set JOT_UPDATE_FEED_URL and JOT_UPDATE_PUBLIC_KEY together, or neither." >&2
  exit 1
fi

# Whatever framework is in build/ goes into the app, so a stale one would ship.
./scripts/build-tinyasr.sh --check || { echo "error: rebuild TinyASR before releasing." >&2; exit 1; }
./scripts/build-transcribe.sh --check || { echo "error: not releasing with that engine." >&2; exit 1; }

echo "▸ Generating project"
xcodegen generate

TEAM_ID="${JOT_TEAM_ID:-WB8643V34A}"
# Prefer a local Developer ID identity (with its private key in the keychain,
# as in CI after importing a .p12 or on a Mac with a local-CSR cert): manual
# signing needs no Apple ID logged into Xcode and also signs the DMG container.
# Without one, fall back to Xcode's cloud-managed automatic signing.
DEVID=$(security find-identity -v -p codesigning 2>/dev/null \
        | grep "Developer ID Application" | grep -F "($TEAM_ID)" | head -1 \
        | sed -E 's/.*"(.*)"/\1/' || true)

INSTALLER=$(security find-identity -v 2>/dev/null \
            | grep "Developer ID Installer:" | grep -F "($TEAM_ID)" | head -1 \
            | sed -E 's/.*"(.*)"/\1/' || true)
if { [ -z "$DEVID" ] || [ -z "$INSTALLER" ]; } && [ -n "$FEED_URL" ]; then
  echo "error: the Sparkle appcast requires a signed DMG and a local Developer ID for $TEAM_ID." >&2
  exit 1
fi

# Keep earlier downloads and their checksums intact between releases.
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"
# ARCHS on the command line, not only in project.yml: a setting there applies
# to Jot.xcodeproj, while JotCore builds as its own project in the graph and
# would still compile an x86_64 slice that nothing links.
if [ -n "$DEVID" ]; then
  echo "▸ Archiving Release (manual signing: $DEVID)"
  env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all \
    xcodebuild archive \
      -project Jot.xcodeproj \
      -scheme Jot \
      -configuration Release \
      -archivePath "$BUILD_DIR/Jot.xcarchive" \
      -destination 'platform=macOS' \
      CODE_SIGN_STYLE=Manual \
      CODE_SIGN_IDENTITY="$DEVID" \
      DEVELOPMENT_TEAM="$TEAM_ID" \
      ENABLE_HARDENED_RUNTIME=YES \
      ARCHS=arm64 \
      JOT_UPDATE_FEED_URL="$FEED_URL" \
      JOT_UPDATE_PUBLIC_KEY="$UPDATE_KEY" \
      -quiet

  echo "▸ Exporting with Developer ID (manual)"
  cat > "$BUILD_DIR/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>developer-id</string>
  <key>teamID</key><string>${TEAM_ID}</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>${DEVID}</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict>
</plist>
PLIST
  env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all \
    xcodebuild -exportArchive \
      -archivePath "$BUILD_DIR/Jot.xcarchive" \
      -exportPath "$BUILD_DIR/export" \
      -exportOptionsPlist "$BUILD_DIR/ExportOptions.plist"
else
  echo "▸ Archiving Release (cloud-managed Developer ID)"
  env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all \
    xcodebuild archive \
      -project Jot.xcodeproj \
      -scheme Jot \
      -configuration Release \
      -archivePath "$BUILD_DIR/Jot.xcarchive" \
      -destination 'platform=macOS' \
      ENABLE_HARDENED_RUNTIME=YES \
      ARCHS=arm64 \
      JOT_UPDATE_FEED_URL="$FEED_URL" \
      JOT_UPDATE_PUBLIC_KEY="$UPDATE_KEY" \
      -allowProvisioningUpdates \
      -quiet

  echo "▸ Exporting with Developer ID (cloud-managed)"
  cat > "$BUILD_DIR/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>developer-id</string>
  <key>teamID</key><string>${TEAM_ID}</string>
  <key>signingStyle</key><string>automatic</string>
</dict>
</plist>
PLIST
  env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all \
    xcodebuild -exportArchive \
      -archivePath "$BUILD_DIR/Jot.xcarchive" \
      -exportPath "$BUILD_DIR/export" \
      -exportOptionsPlist "$BUILD_DIR/ExportOptions.plist" \
      -allowProvisioningUpdates
fi

APP_PATH="$BUILD_DIR/export/$APP_NAME.app"
[ -d "$APP_PATH" ] || { echo "export produced no app"; exit 1; }

# --- Gate 1: it must really be Developer ID-signed, with no debug entitlement.
AUTHORITY=$(codesign -dvv "$APP_PATH" 2>&1 | grep '^Authority=' | head -1)
echo "▸ $AUTHORITY"
case "$AUTHORITY" in
  *"Developer ID Application"*) ;;
  *) echo "error: not Developer ID-signed — Gatekeeper would block this." >&2; exit 1 ;;
esac
ENTITLEMENTS=$(codesign -d --entitlements - "$APP_PATH" 2>/dev/null)
if [[ "$ENTITLEMENTS" == *get-task-allow* ]]; then
  echo "error: get-task-allow present — notarization will reject this build." >&2
  exit 1
fi

# --- Gate 2: notarize, or refuse to produce a shippable-looking artifact.
if xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
  echo "▸ Notarizing (profile: $NOTARY_PROFILE)"
  ditto -c -k --keepParent "$APP_PATH" "$BUILD_DIR/notarize.zip"
  xcrun notarytool submit "$BUILD_DIR/notarize.zip" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP_PATH"
  # Apple, Customizing the notarization workflow (2026-12-27). A ZIP
  # cannot carry a ticket itself. Repack the app after stapling it.
  ZIP="$APP_NAME-$VERSION-macOS-arm64.zip"
  ditto -c -k --keepParent "$APP_PATH" "$BUILD_DIR/$ZIP"
  echo "▸ Checking the app as extracted from the distribution ZIP"
  ditto -x -k "$BUILD_DIR/$ZIP" "$BUILD_DIR/check"
  EXTRACTED="$BUILD_DIR/check/$APP_NAME.app"
  codesign --verify --strict "$EXTRACTED"
  xcrun stapler validate "$EXTRACTED"
  spctl -a -t exec -vv "$EXTRACTED"
  mv "$BUILD_DIR/$ZIP" "$OUTPUT_DIR/"
  (cd "$OUTPUT_DIR" && shasum -a 256 "$ZIP")
  echo "✓ $OUTPUT_DIR/$ZIP"
  LOCAL_ONLY=0
  if [ -z "$DEVID" ] || [ -z "$INSTALLER" ]; then
    echo "warning: a signed DMG requires local Developer ID Application and Installer identities for $TEAM_ID. ZIP only." >&2
    exit 0
  fi
elif [ "${JOT_ALLOW_UNNOTARIZED:-0}" = "1" ]; then
  echo "▸ NOT notarized (JOT_ALLOW_UNNOTARIZED=1) — local use only"
  LOCAL_ONLY=1
else
  echo "error: no '$NOTARY_PROFILE' notarytool profile — refusing to package a release." >&2
  echo "       Anyone you send it to would hit a Gatekeeper wall." >&2
  echo "       Set one up (docs/RELEASING.md), or pass JOT_ALLOW_UNNOTARIZED=1" >&2
  echo "       for a build you will only run yourself." >&2
  exit 1
fi

# Apple, Packaging Mac software for distribution (2026-12-27).
# Notarize inside out so the package also works when copied off the DMG.
if [ "$LOCAL_ONLY" = 1 ]; then
  scripts/make-pkg.sh "$APP_PATH" "$BUILD_DIR/$APP_NAME-LOCAL-ONLY.pkg"
  echo "Local test package only. No public artifacts produced."
  exit 0
fi
PKG="$APP_NAME-$VERSION.pkg"
DMG="$APP_NAME-$VERSION.dmg"
scripts/make-pkg.sh "$APP_PATH" "$BUILD_DIR/$PKG" "$INSTALLER"
xcrun notarytool submit "$BUILD_DIR/$PKG" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$BUILD_DIR/$PKG"
scripts/make-dmg.sh "$BUILD_DIR/$PKG" "$BUILD_DIR/$DMG"
codesign --timestamp --sign "$DEVID" "$BUILD_DIR/$DMG"
xcrun notarytool submit "$BUILD_DIR/$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$BUILD_DIR/$DMG"
scripts/verify-dmg.sh "$BUILD_DIR/$DMG" "$BUILD_DIR/$PKG"
mv "$BUILD_DIR/$PKG" "$OUTPUT_DIR/"
mv "$BUILD_DIR/$DMG" "$OUTPUT_DIR/"
(cd "$OUTPUT_DIR" && shasum -a 256 "$DMG" "$PKG")
DMG="$OUTPUT_DIR/$DMG"

if [ -n "$FEED_URL" ]; then
  # The feed is written from the finished DMG: its entry carries an EdDSA
  # signature over the exact bytes users will download, so it has to come
  # after signing and stapling. generate_appcast ships with the Sparkle
  # package Xcode resolved for the archive, and signs with the private key
  # `generate_keys` left in the login keychain (it may ask to read it).
  echo "▸ Writing the appcast"
  PRODUCTS=$(xcodebuild -project Jot.xcodeproj -scheme Jot -showBuildSettings 2>/dev/null \
             | awk '$1 == "BUILD_DIR" { print $3; exit }')
  APPCAST_TOOL="${PRODUCTS%/Build/Products}/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast"
  [ -x "$APPCAST_TOOL" ] || { echo "error: generate_appcast not found at $APPCAST_TOOL" >&2; exit 1; }
  mkdir -p "$OUTPUT_DIR/updates"
  cp "$DMG" "$OUTPUT_DIR/updates/"
  # Where the DMG will be served from, when that is not next to the feed
  # (a GitHub release serves the two from different paths).
  PREFIX=()
  [ -n "${JOT_UPDATE_DOWNLOAD_PREFIX:-}" ] && PREFIX=(--download-url-prefix "$JOT_UPDATE_DOWNLOAD_PREFIX")
  "$APPCAST_TOOL" ${PREFIX[@]+"${PREFIX[@]}"} \
    -o "$OUTPUT_DIR/updates/$(basename "$FEED_URL")" "$OUTPUT_DIR/updates"
  echo "✓ $OUTPUT_DIR/updates — upload both files; the feed goes to $FEED_URL"
fi

echo "✓ $DMG"
