#!/bin/bash
# Copyright 2026 Mansour Damanpak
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

# Builds the transcribe.cpp native library as an xcframework, for the GGUF
# transcription models (Whisper, Qwen3-ASR, SenseVoice, GigaAM, …).
#
#   ./macos/scripts/build-transcribe.sh [<path-to-transcribe.cpp>]
#   ./macos/scripts/build-transcribe.sh --check
#
# With no argument it clones the pinned revision into build/transcribe.cpp.
# --check builds nothing: it fails, saying why, when a framework is there but
# was not built from the pinned revision. No framework at all passes, because
# the engine is optional.
# The output is build/TranscribeCpp.xcframework, which is gitignored: the
# framework is ~9 MB of machine code and belongs in nobody's git history.
# Nothing in the app requires it — the GGUF engine is only offered when it is
# present (see JotCore's Package.swift), so a clean clone still builds and
# tests without running this.
#
# Why we build it rather than download it: transcribe.cpp published no release
# asset for Apple platforms when this was written. 0.4.2 attaches a
# TranscribeCpp.xcframework.zip (releases page, read 2026-11-25), which a
# remote binaryTarget with a checksum could replace this with once it has been
# checked against what the app links.
#
# arm64 only, deliberately. The GGUF path exists for Metal inference; an
# x86_64 slice would be a CPU-only fallback for hardware the app already does
# not support (Apple silicon, macOS 26+).
set -euo pipefail
cd "$(dirname "$0")/.."

# The pinned revision: transcribe.cpp 0.4.2 (upstream, 2026-11-11; before it,
# Parakeet could answer some clip lengths empty or cut short, #252),
# whose header the Swift and C# bindings are declared from. A commit, not
# `main` — a tag or branch can move, and a moving reference would mean
# a different library from the one the catalog's pins, the engine's status
# handling and the probes were verified against. Moving it is a deliberate
# change: regenerate the framework and re-run the GGUF probes.
TRANSCRIBE_REVISION="${TRANSCRIBE_REVISION:-275cd50d2c4104c204009a197ac091b9687668e5}"
TRANSCRIBE_REPO="${TRANSCRIBE_REPO:-https://github.com/handy-computer/transcribe.cpp}"

BUILD_ROOT="$PWD/build"
OWN_SRC="$BUILD_ROOT/transcribe.cpp"
OBJ="$BUILD_ROOT/transcribe-obj"
STAGE="$BUILD_ROOT/transcribe-stage"
FRAMEWORK_NAME="CTranscribe"
OUT="$BUILD_ROOT/TranscribeCpp.xcframework"
# What $OUT was built from. Beside the framework rather than in it, where Xcode
# would have to sign it.
STAMP="$BUILD_ROOT/TranscribeCpp.revision"
MIN_OS="13.0"

if [ "${1:-}" = "--check" ]; then
  [ -d "$OUT" ] || exit 0
  built="$(cat "$STAMP" 2>/dev/null || echo unknown)"
  [ "$built" = "$TRANSCRIBE_REVISION" ] && exit 0
  case "$built" in
    unknown) from="an unrecorded revision" ;;
    *+changes) from="a changed copy of ${built:0:12}" ;;
    *) from="${built:0:12}" ;;
  esac
  echo "! The GGUF engine was built from $from, not the pinned ${TRANSCRIBE_REVISION:0:12}." >&2
  echo "  Rebuild it: ./macos/scripts/build-transcribe.sh" >&2
  exit 1
fi
SRC="${1:-$OWN_SRC}"

command -v cmake >/dev/null || { echo "cmake not found: brew install cmake" >&2; exit 1; }

# The commit checked out in $SRC, or nothing: a fetch cut short leaves a
# repository with no commit to name. Asked of $SRC alone, because git would
# otherwise answer for the repository this script is in.
source_revision() {
  [ -e "$SRC/.git" ] && git -C "$SRC" rev-parse -q --verify HEAD 2>/dev/null || true
}

if [ "$SRC" = "$OWN_SRC" ] && [ -d "$SRC" ] && [ "$(source_revision)" != "$TRANSCRIBE_REVISION" ]; then
  # An older pin, or a fetch cut short; only a checkout made here is replaced.
  rm -rf "$SRC"
fi
if [ ! -d "$SRC" ]; then
  [ "$SRC" = "$OWN_SRC" ] || { echo "no transcribe.cpp at $SRC" >&2; exit 1; }
  echo "==> fetching transcribe.cpp @ $TRANSCRIBE_REVISION"
  mkdir -p "$SRC"
  # Fetched by revision rather than cloned by branch, so a commit works and
  # not only a branch or tag. GitHub serves a bare commit to a shallow fetch;
  # a server that does not falls back to the branch and checks out from there.
  git init -q "$SRC"
  git -C "$SRC" remote add origin "$TRANSCRIBE_REPO"
  if ! git -C "$SRC" fetch --depth 1 -q origin "$TRANSCRIBE_REVISION" 2>/dev/null; then
    echo "==> server would not serve that revision directly; fetching the branch"
    git -C "$SRC" fetch -q origin
  fi
  git -C "$SRC" -c advice.detachedHead=false checkout -q --detach "$TRANSCRIBE_REVISION"
fi
echo "==> source: $SRC"
BUILT_REVISION="$(source_revision)"
BUILT_REVISION="${BUILT_REVISION:-unknown}"
if [ -e "$SRC/.git" ] && [ -n "$(git -C "$SRC" status --porcelain --untracked-files=no)" ]; then
  BUILT_REVISION="$BUILT_REVISION+changes"
fi
echo "==> revision: $BUILT_REVISION"
if [ "$BUILT_REVISION" != "$TRANSCRIBE_REVISION" ]; then
  # Not fatal: the path may be a working copy passed in deliberately. Said out
  # loud, because the bindings are declared against one specific header.
  echo "==> NOTE: this is not the pinned revision ($TRANSCRIBE_REVISION)" >&2
fi

# 1. Static libtranscribe + ggml, Metal on, with the shader library embedded
#    so no .metallib has to ship beside the binary.
configure=(
  -B "$OBJ" -S "$SRC" -G "Unix Makefiles"
  -DCMAKE_BUILD_TYPE=Release
  -DCMAKE_OSX_SYSROOT=macosx
  -DCMAKE_OSX_ARCHITECTURES=arm64
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_OS"
  -DTRANSCRIBE_BUILD_SHARED=OFF
  -DTRANSCRIBE_BUILD_TESTS=OFF
  -DTRANSCRIBE_BUILD_EXAMPLES=OFF
  -DTRANSCRIBE_BUILD_TOOLS=OFF
  -DTRANSCRIBE_INSTALL=OFF
  -DTRANSCRIBE_USE_OPENMP=OFF
  -DGGML_OPENMP=OFF
  -DGGML_NATIVE=OFF
  -DTRANSCRIBE_METAL=ON
  -DGGML_METAL=ON
  -DGGML_METAL_EMBED_LIBRARY=ON
)
# Objects are reused only for the same source, flags and tools: every archive
# found in $OBJ is linked below, and one left by another revision with a
# different set of files would be linked too.
configured="$OBJ/configured.txt"
with="$(printf '%s\n' "$BUILT_REVISION" "$(cmake --version | head -1)" "$(xcodebuild -version)" "${configure[@]}")"
if [ -d "$OBJ" ] && [ "$(cat "$configured" 2>/dev/null)" != "$with" ]; then
  rm -rf "$OBJ"
fi
echo "==> configure"
cmake "${configure[@]}"
# Only once it worked: what a failed configure leaves is not reused.
printf '%s\n' "$with" > "$configured"

echo "==> build"
cmake --build "$OBJ" --target transcribe --config Release --parallel

# 2. One dynamic library, force-loading every archive.
#
#    A DYNAMIC framework, not a static .a, and `-force_load` rather than
#    `libtool -static` — both from transcribe.cpp's own build notes, and both
#    load-bearing:
#      * ggml-metal is Objective-C and builds libdispatch objects during Metal
#        device init. In a static archive that runtime metadata has to be
#        realized by the consumer's final link, and an app that links it
#        without -ObjC/-force_load aborts at launch with
#        "-[OS_dispatch_mach_msg _setContext:]: unrecognized selector".
#        A dylib registers its Objective-C image with dyld normally.
#      * `libtool -static` dedups archive members by basename, which would
#        silently drop the per-family model.cpp.o, encoder.cpp.o and friends.
FRAMEWORK="$STAGE/$FRAMEWORK_NAME.framework"
rm -rf "$STAGE"
mkdir -p "$FRAMEWORK/Versions/A/Headers" "$FRAMEWORK/Versions/A/Modules" "$FRAMEWORK/Versions/A/Resources"
ln -sf A "$FRAMEWORK/Versions/Current"
ln -sf Versions/Current/Headers "$FRAMEWORK/Headers"
ln -sf Versions/Current/Modules "$FRAMEWORK/Modules"
ln -sf Versions/Current/Resources "$FRAMEWORK/Resources"
ln -sf "Versions/Current/$FRAMEWORK_NAME" "$FRAMEWORK/$FRAMEWORK_NAME"

force_args=()
while IFS= read -r archive; do
  [ -n "$archive" ] && force_args+=(-Wl,-force_load,"$archive")
done < <(find "$OBJ" \( -name 'libtranscribe.a' -o -name 'libggml*.a' \) | sort)
[ ${#force_args[@]} -gt 0 ] || { echo "no static archives found in $OBJ" >&2; exit 1; }
echo "==> link ${#force_args[@]} archives into $FRAMEWORK_NAME"

xcrun -sdk macosx clang++ -dynamiclib \
  -isysroot "$(xcrun --sdk macosx --show-sdk-path)" \
  -arch arm64 \
  "-mmacosx-version-min=$MIN_OS" \
  "${force_args[@]}" \
  -framework Foundation -framework Metal -framework MetalKit -framework Accelerate \
  -install_name "@rpath/$FRAMEWORK_NAME.framework/Versions/A/$FRAMEWORK_NAME" \
  -o "$FRAMEWORK/Versions/A/$FRAMEWORK_NAME"

# 3. Headers, flattened. A framework's Headers directory is not on the
#    quoted-include path for subdirectories, so the public headers'
#    `#include "transcribe/x.h"` would not resolve; flattening and rewriting
#    the prefix in the STAGED copies (never the source) is the layout
#    llama.cpp and whisper.cpp use. Swift imports the module, not the paths.
HEADERS="$FRAMEWORK/Versions/A/Headers"
cp "$SRC/include/transcribe.h" "$HEADERS/"
cp "$SRC"/include/transcribe/*.h "$HEADERS/"
/usr/bin/sed -i '' 's|#include "transcribe/|#include "|g' "$HEADERS"/*.h

{
  echo "framework module $FRAMEWORK_NAME {"
  for header in "$HEADERS"/*.h; do
    echo "    header \"$(basename "$header")\""
  done
  cat <<'MODULEMAP'

    link "c++"
    link "z"
    link framework "Accelerate"
    link framework "Metal"
    link framework "Foundation"

    export *
}
MODULEMAP
} > "$FRAMEWORK/Versions/A/Modules/module.modulemap"

cat > "$FRAMEWORK/Versions/A/Resources/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleExecutable</key><string>$FRAMEWORK_NAME</string>
    <key>CFBundleIdentifier</key><string>com.transcribe.$FRAMEWORK_NAME</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>$FRAMEWORK_NAME</string>
    <key>CFBundlePackageType</key><string>FMWK</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>MinimumOSVersion</key><string>$MIN_OS</string>
    <key>CFBundleSupportedPlatforms</key><array><string>MacOSX</string></array>
    <key>DTPlatformName</key><string>macosx</string>
</dict>
</plist>
PLIST

# 4. Wrap it, because the Swift binding's binaryTarget takes an xcframework.
echo "==> create xcframework"
rm -rf "$OUT" "$STAMP"
xcrun xcodebuild -create-xcframework -framework "$FRAMEWORK" -output "$OUT" >/dev/null
printf '%s\n' "$BUILT_REVISION" > "$STAMP"

echo "==> built $OUT"
du -sh "$OUT"

# JotCore's manifest decides whether the GGUF engine exists by looking for
# this file, and SwiftPM caches a manifest until it changes. Without this
# touch the framework is here and the engine still does not compile, with
# nothing to say why.
touch JotCore/Package.swift
echo "==> touched JotCore/Package.swift so SwiftPM re-reads the manifest"
echo "    next: ./scripts/build.sh macos"
