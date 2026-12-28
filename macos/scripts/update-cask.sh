#!/bin/bash
# Copyright 2026 Mansour Damanpak
# SPDX-License-Identifier: Apache-2.0
# Homebrew Cask Cookbook, URL and SHA-256 stanzas, checked 2026-12-28.
set -euo pipefail

tag=${1:?usage: update-cask.sh TAG [release-directory]}
repo=$(cd "$(dirname "$0")/../.." && pwd)
dist=${2:-"$repo/macos/build/release"}
version=$(awk '$1 == "MARKETING_VERSION:" {gsub(/"/, "", $2); print $2; exit}' "$repo/macos/project.yml")
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || "${tag#v}" != "$version" ]]; then
  echo "error: tag $tag does not match the current Mac version $version" >&2
  exit 1
fi

archive="WhisperJot-$version-macOS-arm64.zip"
base=https://github.com/cyanxxy/whisperjot
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# A draft, a replaced asset, or a stale local ZIP must never change the tap.
test -s "$dist/$archive" || { echo "error: missing $dist/$archive" >&2; exit 1; }
curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
  --retry 3 --max-time 120 "$base/releases/download/$tag/$archive" -o "$tmp/public.zip"
cmp "$dist/$archive" "$tmp/public.zip"
unzip -tq "$tmp/public.zip" >/dev/null
sha=$(shasum -a 256 "$tmp/public.zip" | awk '{print $1}')
cat > "$tmp/whisperjot.rb" <<RUBY
cask "whisperjot" do
  version "$version"
  sha256 "$sha"

  url "$base/releases/download/${tag%"$version"}#{version}/WhisperJot-#{version}-macOS-arm64.zip"
  name "WhisperJot"
  desc "Dictate text at the cursor with on-device or cloud transcription"
  homepage "$base"

  depends_on arch: :arm64
  depends_on macos: :tahoe

  app "WhisperJot.app"
end
RUBY
mkdir -p "$repo/Casks"
mv "$tmp/whisperjot.rb" "$repo/Casks/whisperjot.rb"
echo "Verified Homebrew download for $tag ($sha)"
