#!/bin/bash
# Copyright 2026 Mansour Damanpak
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

app=${1:?usage: make-pkg.sh path/to/app output.pkg [installer-identity]}
out=${2:?missing output.pkg}
identity=${3:-}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

info="$app/Contents/Info.plist"
name=$(plutil -extract CFBundleName raw "$info")
id=$(plutil -extract CFBundleIdentifier raw "$info")
version=$(plutil -extract CFBundleShortVersionString raw "$info")
minOS=$(plutil -extract LSMinimumSystemVersion raw "$info")
[[ "$name" =~ ^[a-zA-Z0-9]+$ && "$id" =~ ^[a-zA-Z0-9.-]+$ && "$version" =~ ^[0-9.]+$ && "$minOS" =~ ^[0-9.]+$ ]]
[[ -n "$identity" || "$out" == *-LOCAL-ONLY.pkg ]] || { echo "Missing Developer ID Installer" >&2; exit 1; }
codesign --verify --strict "$app"
mkdir "$work/root"
ditto "$app" "$work/root/$name.app"

# Apple pkgbuild(1), 2026-12-27. "upgrade" installs on a clean Mac and
# replaces the whole bundle atomically. "update" would leave obsolete files.
cat > "$work/component.plist" <<PLIST
<plist version="1.0"><array><dict>
  <key>RootRelativeBundlePath</key><string>$name.app</string>
  <key>BundleIsRelocatable</key><false/>
  <key>BundleHasStrictIdentifier</key><true/>
  <key>BundleIsVersionChecked</key><true/>
  <key>BundleOverwriteAction</key><string>upgrade</string>
</dict></array></plist>
PLIST
pkgbuild --root "$work/root" --install-location /Applications \
  --component-plist "$work/component.plist" --identifier "$id.pkg" \
  --version "$version" --ownership recommended "$work/App.pkg"

# Distribution Definition XML Reference and productbuild(1), 2026-12-27.
# Let Installer ask for a normal quit so an active recording can finish.
cat > "$work/Distribution" <<XML
<installer-gui-script minSpecVersion="2">
  <title>$name</title>
  <options customize="never" require-scripts="false" hostArchitectures="arm64"/>
  <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true"/>
  <volume-check><allowed-os-versions><os-version min="$minOS"/></allowed-os-versions></volume-check>
  <conclusion file="conclusion.html" mime-type="text/html"/>
  <choices-outline><line choice="app"/></choices-outline>
  <choice id="app" visible="false" title="$name"><pkg-ref id="$id.pkg"/></choice>
  <pkg-ref id="$id.pkg" version="$version">App.pkg</pkg-ref>
  <pkg-ref id="$id.pkg"><must-close><app id="$id"/></must-close></pkg-ref>
</installer-gui-script>
XML
mkdir "$work/resources"
cat > "$work/resources/conclusion.html" <<HTML
<!doctype html><meta charset="utf-8">
<p><b>Next, open $name from Applications.</b> Closing this installer won’t start the app.</p>
<p>Setup will guide you through your transcription service, microphone and typing access.
You can also click the waveform in the menu bar and choose <b>Run Setup…</b>.</p>
<p>If you upgraded, your settings and History stay in place.</p>
HTML
sign=()
if [ -n "$identity" ]; then sign=(--sign "$identity" --timestamp); fi
productbuild --distribution "$work/Distribution" --package-path "$work" \
  --resources "$work/resources" ${sign[@]+"${sign[@]}"} "$out"
