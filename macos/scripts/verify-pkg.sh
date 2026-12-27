#!/bin/bash
# Copyright 2026 Mansour Damanpak
# SPDX-License-Identifier: Apache-2.0

# Check the finished package without installing on the release Mac. Apple
# Distribution Definition XML Reference and pkgbuild(1), checked 2026-12-27.
set -euo pipefail
pkg=${1:?usage: verify-pkg.sh installer.pkg}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

pkgutil --expand-full "$pkg" "$tmp/expanded"
dist="$tmp/expanded/Distribution"
component="$tmp/expanded/App.pkg"
info="$component/PackageInfo"
app="$component/Payload/WhisperJot.app"
plist="$app/Contents/Info.plist"
id=$(plutil -extract CFBundleIdentifier raw "$plist")
os=$(plutil -extract LSMinimumSystemVersion raw "$plist")
version=$(plutil -extract CFBundleShortVersionString raw "$plist")

expect() {
  local actual
  actual=$(xmllint --xpath "string($2)" "$1")
  if [ "$actual" != "$3" ]; then
    echo "error: $2 expected '$3', got '$actual'" >&2
    exit 1
  fi
}
expect "$dist" '//options/@hostArchitectures' arm64
expect "$dist" '//os-version/@min' "$os"
expect "$dist" '//must-close/app/@id' "$id"
expect "$dist" '//domains/@enable_localSystem' true
expect "$info" '/pkg-info/@install-location' /Applications
expect "$info" '/pkg-info/@version' "$version"
expect "$info" '/pkg-info/@relocatable' false
expect "$info" '/pkg-info/bundle/@path' ./WhisperJot.app
expect "$info" '//upgrade-bundle/bundle/@id' "$id"
expect "$info" '//strict-identifier/bundle/@id' "$id"
expect "$info" '//bundle-version/bundle/@id' "$id"
expect "$info" 'count(//scripts/*)' 0
installer -pkg "$pkg" -target / -showChoicesXML > "$tmp/choices.plist"
test "$(plutil -extract 0.childItems.0.choiceIsSelected raw "$tmp/choices.plist")" = 1
codesign --verify --strict "$app"
xcrun stapler validate "$app"
spctl -a -t exec -vv "$app"
echo "Verified $id $version for macOS $os+"
