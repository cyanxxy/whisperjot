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

# Builds a signed, notarized, stapled WhisperJot.app and packages it as a DMG.
#
#   scripts/release.sh
#
# Signing is cloud-managed through the Apple account Xcode is signed into, so
# there is no identity to pass; JOT_TEAM_ID overrides the team if needed. The
# default below must stay equal to DEVELOPMENT_TEAM in project.yml — exporting
# under a different team produces a build macOS treats as a different app, so
# every existing user loses their accessibility and microphone grants.
#
# Anything you hand to another person MUST be Developer ID-signed and notarized,
# or Gatekeeper refuses to open it (macOS 15+ removed the right-click-Open
# bypass). This script fails loudly rather than emitting a DMG that looks
# shippable and is not. See docs/RELEASING.md.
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
BUILD_DIR="build/release"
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
./scripts/build-transcribe.sh --check || { echo "error: not releasing with that engine." >&2; exit 1; }

echo "▸ Generating project"
xcodegen generate

TEAM_ID="${JOT_TEAM_ID:-WB8643V34A}"
# Prefer a local Developer ID identity (with its private key in the keychain,
# as in CI after importing a .p12 or on a Mac with a local-CSR cert): manual
# signing needs no Apple ID logged into Xcode and also signs the DMG container.
# Without one, fall back to Xcode's cloud-managed automatic signing.
DEVID=$(security find-identity -v -p codesigning 2>/dev/null \
        | grep "Developer ID Application" | head -1 \
        | sed -E 's/.*"(.*)"/\1/' || true)

rm -rf "$BUILD_DIR"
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
if codesign -d --entitlements :- "$APP_PATH" 2>/dev/null | grep -q 'get-task-allow'; then
  echo "error: get-task-allow present — notarization will reject this build." >&2
  exit 1
fi

# --- Gate 2: notarize, or refuse to produce a shippable-looking artifact.
if xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
  echo "▸ Notarizing (profile: $NOTARY_PROFILE)"
  ditto -c -k --keepParent "$APP_PATH" "$BUILD_DIR/notarize.zip"
  xcrun notarytool submit "$BUILD_DIR/notarize.zip" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP_PATH"
  echo "▸ Gatekeeper assessment"
  spctl -a -t exec -vv "$APP_PATH"
  SUFFIX=""
elif [ "${JOT_ALLOW_UNNOTARIZED:-0}" = "1" ]; then
  echo "▸ NOT notarized (JOT_ALLOW_UNNOTARIZED=1) — local use only"
  SUFFIX="-UNNOTARIZED-DO-NOT-SHARE"
else
  echo "error: no '$NOTARY_PROFILE' notarytool profile — refusing to build a DMG." >&2
  echo "       Anyone you send it to would hit a Gatekeeper wall." >&2
  echo "       Set one up (docs/RELEASING.md), or pass JOT_ALLOW_UNNOTARIZED=1" >&2
  echo "       for a build you will only run yourself." >&2
  exit 1
fi

echo "▸ Building DMG"
scripts/make-dmg.sh "$APP_PATH" "$BUILD_DIR/$APP_NAME-$VERSION$SUFFIX.dmg"
DMG="$BUILD_DIR/$APP_NAME-$VERSION$SUFFIX.dmg"

if [ -z "$SUFFIX" ]; then
  # The CONTAINER needs its own signature. A notarization ticket alone is not
  # enough: Gatekeeper assesses the disk image before anything is mounted, and
  # an unsigned DMG is "rejected: no usable signature" — the wall we are trying
  # to spare people. Xcode's cloud-managed Developer ID key cannot sign here
  # (codesign has no local private key), so this needs a Developer ID
  # certificate created from a local CSR — see docs/RELEASING.md.
  if [ -n "$DEVID" ]; then
    echo "▸ Signing the disk image as: $DEVID"
    codesign --force --timestamp --sign "$DEVID" "$DMG"
  else
    echo "warning: no local Developer ID identity — the DMG cannot be signed." >&2
    echo "         The app inside is notarized and will open fine once copied," >&2
    echo "         but opening the DMG itself may warn. See docs/RELEASING.md." >&2
  fi

  echo "▸ Notarizing the DMG"
  xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG"
  echo "▸ Final assessment"
  spctl -a -t open --context context:primary-signature -vv "$DMG" || true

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
    mkdir -p "$BUILD_DIR/updates"
    cp "$DMG" "$BUILD_DIR/updates/"
    # Where the DMG will be served from, when that is not next to the feed
    # (a GitHub release serves the two from different paths).
    PREFIX=()
    [ -n "${JOT_UPDATE_DOWNLOAD_PREFIX:-}" ] && PREFIX=(--download-url-prefix "$JOT_UPDATE_DOWNLOAD_PREFIX")
    "$APPCAST_TOOL" ${PREFIX[@]+"${PREFIX[@]}"} \
      -o "$BUILD_DIR/updates/$(basename "$FEED_URL")" "$BUILD_DIR/updates"
    echo "✓ $BUILD_DIR/updates — upload both files; the feed goes to $FEED_URL"
  fi
fi

echo "✓ $DMG"
