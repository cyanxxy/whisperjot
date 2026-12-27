#!/bin/bash
# Copyright 2026 Mansour Damanpak
# SPDX-License-Identifier: Apache-2.0

# Apple, Packaging Mac software for distribution (2026-12-27).
set -euo pipefail

image=${1:?usage: verify-dmg.sh installer.dmg [installer.pkg]}
temp=$(mktemp -d)
mount="$temp/volume"
mounted=false
cleanup() {
  if "$mounted"; then
    hdiutil detach "$mount" -quiet || return 1
  fi
  rm -rf "$temp"
}
trap cleanup EXIT

hdiutil verify "$image" -quiet
codesign --verify --strict "$image"
xcrun stapler validate "$image"
spctl -a -t open --context context:primary-signature -vv "$image"
hdiutil attach "$image" -readonly -nobrowse -noautoopen -mountpoint "$mount" -quiet
mounted=true
pkg="$temp/Install WhisperJot.pkg"
cp "$mount/Install WhisperJot.pkg" "$pkg"
test ! -e "$mount/WhisperJot.app"
hdiutil detach "$mount" -quiet
mounted=false
if [ -n "${2:-}" ]; then cmp "$pkg" "$2"; fi
pkgutil --check-signature "$pkg"
xcrun stapler validate "$pkg"
spctl -a -t install -vv "$pkg"
"$(dirname "$0")/verify-pkg.sh" "$pkg"
