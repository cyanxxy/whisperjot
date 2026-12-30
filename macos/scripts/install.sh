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
#   JOT_INSTALL_DIR=/some/folder scripts/install.sh     # instead of /Applications
#
# The installed copy is only removed once the new one is running. If anything
# goes wrong before that, or the script is stopped, the old copy goes back; if
# it is killed outright, the next run puts things right.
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
DEST_DIR="${JOT_INSTALL_DIR:-/Applications}"

./scripts/preflight.sh

executable=$(awk '$1 == "PRODUCT_NAME:" { print $2; exit }' project.yml | tr -d '"')
name="$executable.app"
app="$DERIVED/Build/Products/Release/$name"
installed="$DEST_DIR/$name"
staging="$DEST_DIR/.$name.installing"
previous="$DEST_DIR/.$name.previous"

running() { pgrep -x "$executable" >/dev/null; }

# Still there two seconds after it appeared: a copy that can't load quits at once.
stays_open() {
  for _ in $(seq 1 20); do
    if running; then
      sleep 2
      running
      return
    fi
    sleep 0.5
  done
  return 1
}

version_of() {
  local plist="$1/Contents/Info.plist"
  echo "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")" \
    "($(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist"))"
}

replacing=""
was_running=""
finish() {
  local status=$?
  trap '' INT TERM HUP
  rm -rf "$staging"
  if [[ -n "$replacing" ]]; then
    if running; then
      # Stopped while the new copy was opening, and it did open.
      rm -rf "$previous"
    else
      if [[ -d "$previous" ]]; then
        rm -rf "$installed"
        mv "$previous" "$installed"
        echo "  Put the previous copy back." >&2
      fi
      if [[ -n "$was_running" && -d "$installed" ]]; then open "$installed" || true; fi
    fi
  fi
  exit "$status"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# What an earlier run left if it was killed while replacing the app. With both
# copies there, the installed one is only known to work if it is running now;
# otherwise the previous one stays as the copy to go back to.
if [[ -d "$previous" ]]; then
  if [[ ! -d "$installed" ]]; then
    echo "▸ Putting back the copy an interrupted install set aside"
    mv "$previous" "$installed"
  elif running; then
    rm -rf "$previous"
  fi
fi

# The team is the OU of the first valid Apple Development identity. A lookup
# that fails is the same as having no certificate, not a reason to stop.
team="${JOT_TEAM_ID:-}"
if [[ -z "$team" ]]; then
  identity=$(security find-identity -v -p codesigning 2>/dev/null \
    | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -1 || true)
  if [[ -n "$identity" ]]; then
    team=$(security find-certificate -c "$identity" -p 2>/dev/null \
      | openssl x509 -noout -subject 2>/dev/null \
      | sed -n 's/.*OU *= *\([A-Z0-9]\{10\}\).*/\1/p' || true)
  fi
fi

if [[ -n "$team" ]]; then
  echo "▸ Signing under team $team"
  signing=(DEVELOPMENT_TEAM="$team" CODE_SIGN_STYLE=Automatic CODE_SIGN_IDENTITY="Apple Development"
           CODE_SIGNING_REQUIRED=YES -allowProvisioningUpdates)
else
  echo "! No Apple Development certificate found — signing ad hoc."
  echo "  Accessibility and your API keys will need setting up again after every install."
  echo "  Fix: sign in with any Apple ID in Xcode › Settings › Accounts."
  signing=(CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual CODE_SIGNING_REQUIRED=NO)
fi

# An engine someone chose to build follows the pin; one nobody built stays out.
if ! ./scripts/build-transcribe.sh --check; then
  echo "▸ Rebuilding the GGUF engine"
  ./scripts/build-transcribe.sh
fi
if ! ./scripts/build-tinyasr.sh --check; then
  ./scripts/build-tinyasr.sh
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

[[ -d "$app" ]] || { echo "✗ Build produced no app" >&2; exit 1; }
bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")
new_version=$(version_of "$app")
old_version=""

# macOS keeps permissions, and access to saved keys, for apps that meet the
# designated requirement of the one they were granted to.
if [[ -d "$installed" ]]; then
  old_version=$(version_of "$installed" 2>/dev/null || true)
  requirement=$(codesign -d -r- "$installed" 2>/dev/null \
    | sed -n 's/^#* *designated => //p' || true)
  if ! codesign --verify -R="$requirement" "$app" 2>/dev/null; then
    echo "! This copy is signed differently from the installed one."
    if [[ -n "$team" ]]; then
      echo "  macOS will ask for Accessibility again, and may ask for your login"
      echo "  password to read saved keys."
    else
      echo "  macOS will ask for Accessibility again, and saved API keys will need"
      echo "  pasting again."
    fi
  fi
fi

echo "▸ Copying to $DEST_DIR"
rm -rf "$staging"
ditto "$app" "$staging"
codesign --verify --strict "$staging" \
  || { echo "✗ The copy in $DEST_DIR is damaged. Is the disk full?" >&2; exit 1; }

# A normal quit, so a dictation in progress is finalized and saved first. Every
# running copy goes, wherever it was launched from — two copies fight over the
# dictation key.
if running; then
  echo "▸ Quitting the running $executable"
  was_running=1
  for _ in $(seq 1 20); do
    running || break
    osascript -e "tell application id \"$bundle_id\" to quit" >/dev/null 2>&1 || true
    sleep 0.5
  done
  if running; then
    echo "✗ $executable did not quit. Quit it from the menu bar, then run this again." >&2
    exit 1
  fi
fi

echo "▸ Installing $installed"
replacing=1
# mv would put one app inside the other if its destination were still there.
if [[ -d "$previous" ]]; then
  rm -rf "$installed"
elif [[ -d "$installed" ]]; then
  mv "$installed" "$previous"
fi
mv "$staging" "$installed"
if ! open "$installed" || ! stays_open; then
  echo "✗ The new $executable didn't open." >&2
  exit 1
fi
replacing=""
rm -rf "$previous"

if [[ -z "$old_version" ]]; then
  echo "✓ Installed $executable $new_version"
elif [[ "$old_version" == "$new_version" ]]; then
  echo "✓ Reinstalled $executable $new_version"
else
  echo "✓ Updated $executable $old_version → $new_version"
fi
