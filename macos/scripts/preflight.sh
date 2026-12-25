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

# Says everything this Mac still needs before it can build and install the app,
# all at once, and how to fix each. Changes nothing. install.sh runs it first;
# it also runs alone:
#
#   scripts/preflight.sh
set -euo pipefail
cd "$(dirname "$0")/.."

DEST_DIR="${JOT_INSTALL_DIR:-/Applications}"
MIN_XCODE=27
MIN_MACOS=$(awk '$1 == "MACOSX_DEPLOYMENT_TARGET:" { print $2; exit }' project.yml | tr -d '"')

# True under Rosetta too, where `uname -m` says x86_64.
if [[ "$(sysctl -n hw.optional.arm64 2>/dev/null || true)" != 1 ]]; then
  echo "✗ WhisperJot needs an Apple silicon Mac." >&2
  exit 1
fi

problems=""
problem() { # what is wrong, then one line per step that fixes it
  problems+="  • $1"$'\n'
  shift
  local step
  for step in "$@"; do problems+="      $step"$'\n'; done
}

at_least() { # version, minimum
  [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" == "$2" ]]
}

# The newest Xcode on this Mac, selected or not: "<version> <path>".
newest_xcode() {
  { ls -d /Applications/Xcode*.app
    mdfind "kMDItemCFBundleIdentifier == 'com.apple.dt.Xcode'"
  } 2>/dev/null | sort -u | while IFS= read -r path; do
    version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
      "$path/Contents/Info.plist" 2>/dev/null) && echo "$version $path"
  done | sort -V | tail -1
}

macos=$(sw_vers -productVersion)
if ! at_least "$macos" "$MIN_MACOS"; then
  problem "macOS $macos is too old. WhisperJot needs $MIN_MACOS or later." \
    "System Settings → General → Software Update"
fi

# The Command Line Tools have no xcodebuild of their own: with them selected,
# /usr/bin/xcodebuild only prints an xcode-select error.
selected=$(xcode-select -p 2>/dev/null || true)
newest=$(newest_xcode || true)
newest_version="${newest%% *}"
newest_path="${newest#* }"
if [[ -x "$selected/usr/bin/xcodebuild" ]]; then
  version=$("$selected/usr/bin/xcodebuild" -version 2>/dev/null | sed -n 's/^Xcode //p' || true)
  if [[ -n "$version" ]] && ! at_least "$version" "$MIN_XCODE"; then
    if [[ -n "$newest" ]] && at_least "$newest_version" "$MIN_XCODE"; then
      problem "Xcode $version is selected, but this needs $MIN_XCODE or later." \
        "sudo xcode-select -s \"$newest_path\""
    else
      problem "Xcode $version is too old. This needs $MIN_XCODE or later." \
        "Update it in the App Store"
    fi
  elif [[ -z "$version" ]] || ! "$selected/usr/bin/xcodebuild" -checkFirstLaunchStatus >/dev/null 2>&1; then
    problem "Xcode hasn't finished setting up." "sudo xcodebuild -runFirstLaunch"
  fi
elif [[ -z "$newest" ]]; then
  problem "Xcode is missing. The Command Line Tools alone aren't enough." \
    "Install Xcode $MIN_XCODE or later from the App Store, then:" \
    "sudo xcode-select -s /Applications/Xcode.app"
else
  steps=()
  at_least "$newest_version" "$MIN_XCODE" \
    || steps+=("Update it in the App Store (it's $newest_version, this needs $MIN_XCODE or later), then:")
  problem "Xcode is installed but not selected." \
    ${steps[@]+"${steps[@]}"} "sudo xcode-select -s \"$newest_path\""
fi

if ! command -v xcodegen >/dev/null; then
  if command -v brew >/dev/null; then
    problem "xcodegen is missing." "brew install xcodegen"
  else
    problem "xcodegen is missing." "Install Homebrew from https://brew.sh, then:" "brew install xcodegen"
  fi
fi

if [[ ! -d "$DEST_DIR" || ! -w "$DEST_DIR" ]]; then
  problem "This account can't add apps to $DEST_DIR." "Run this from an administrator account"
fi

if [[ -n "$problems" ]]; then
  printf "✗ This Mac isn't ready to build WhisperJot yet:\n\n%s\nThen run this again.\n" "$problems" >&2
  exit 1
fi
