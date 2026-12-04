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

# Builds the app (Release) and installs it in /Applications, replacing and
# relaunching any copy that is running. One command, from a clone or an update:
#
#   scripts/install.sh                 # finds your signing team itself
#   JOT_TEAM_ID=XXXXXXXXXX scripts/install.sh
#
# Signing: with an "Apple Development" certificate in the keychain (any Apple
# ID works; Xcode › Settings › Accounts), the app is signed under its team,
# read from the certificate. macOS then knows it as the same app across
# installs, so Accessibility is granted once. Without one it signs ad hoc and
# says so: every install is then a new app to macOS, and Accessibility has to
# be granted again each time.
#
# For your own Mac only. A copy for anyone else must be Developer ID-signed
# and notarized: scripts/release.sh.
set -euo pipefail
cd "$(dirname "$0")/.."

DERIVED="build/install"
DEST_DIR="/Applications"

if ! command -v xcodegen >/dev/null; then
  echo "✗ xcodegen is missing. Install it with: brew install xcodegen" >&2
  exit 1
fi

# The team is the OU of the first valid Apple Development identity.
team="${JOT_TEAM_ID:-}"
if [[ -z "$team" ]]; then
  identity=$(security find-identity -v -p codesigning 2>/dev/null \
    | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -1)
  if [[ -n "$identity" ]]; then
    team=$(security find-certificate -c "$identity" -p 2>/dev/null \
      | openssl x509 -noout -subject 2>/dev/null \
      | sed -n 's/.*OU *= *\([A-Z0-9]\{10\}\).*/\1/p')
  fi
fi

if [[ -n "$team" ]]; then
  echo "▸ Signing under team $team"
  signing=(DEVELOPMENT_TEAM="$team" CODE_SIGN_STYLE=Automatic CODE_SIGN_IDENTITY="Apple Development"
           CODE_SIGNING_REQUIRED=YES -allowProvisioningUpdates)
else
  echo "! No Apple Development certificate found — signing ad hoc."
  echo "  Accessibility will need granting again after every install."
  echo "  Fix: sign in with any Apple ID in Xcode › Settings › Accounts."
  signing=(CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual CODE_SIGNING_REQUIRED=NO)
fi

# An engine someone chose to build follows the pin; one nobody built stays out.
if ! ./scripts/build-transcribe.sh --check; then
  echo "▸ Rebuilding the GGUF engine"
  ./scripts/build-transcribe.sh
fi

echo "▸ Building (Release)"
xcodegen generate --quiet
# Some corporate-managed git configs set safe.bareRepository=explicit, which
# breaks SPM's bare clone cache.
#
# ARCHS is passed here as well as in project.yml: the app is Apple silicon
# only (project.yml says why), but a setting in project.yml applies to
# Jot.xcodeproj alone, while JotCore builds as its own project in the graph
# and would still compile an x86_64 slice that nothing links.
env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all \
  xcodebuild build \
    -project Jot.xcodeproj \
    -scheme Jot \
    -configuration Release \
    -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$DERIVED" \
    ARCHS=arm64 \
    -quiet "${signing[@]}"

app=$(find "$DERIVED/Build/Products/Release" -maxdepth 1 -name '*.app' | head -1)
[[ -n "$app" ]] || { echo "✗ Build produced no app" >&2; exit 1; }
name=$(basename "$app")
bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")
executable=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")

# A normal quit, so a dictation in progress is finalized and saved first. Every
# running copy goes, wherever it was launched from — two copies fight over the
# dictation key.
if pgrep -x "$executable" >/dev/null; then
  echo "▸ Quitting the running $executable"
  for _ in $(seq 1 20); do
    pgrep -x "$executable" >/dev/null || break
    osascript -e "tell application id \"$bundle_id\" to quit" >/dev/null 2>&1 || true
    sleep 0.5
  done
  if pgrep -x "$executable" >/dev/null; then
    echo "✗ $executable did not quit. Quit it from the menu bar, then run this again." >&2
    exit 1
  fi
fi

echo "▸ Installing to $DEST_DIR/$name"
staging="$DEST_DIR/.$name.installing"
rm -rf "$staging"
ditto "$app" "$staging"
rm -rf "${DEST_DIR:?}/$name"
mv "$staging" "$DEST_DIR/$name"

open "$DEST_DIR/$name"
echo "✓ Installed and launched $name"
if [[ -z "$team" ]]; then
  echo "  Grant Accessibility again when it asks (ad-hoc build)."
fi
