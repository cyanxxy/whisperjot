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

# Build the optional, CPU-only TinyASR engine. No speech packs are bundled.
# ./macos/scripts/build-tinyasr.sh [<local TinyASR Git checkout> | --check]
# TinyASR's Cargo.toml, tinyasr.h, and Apple's "Creating a multiplatform
# binary framework bundle" checked 2026-12-30.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/build/TinyASR.xcframework"
stamp="$root/build/TinyASR.revision"
revision=c2e03f26442ab2e4b9e14c3919a85eede2f86d84
compiler=1.96.0
target=aarch64-apple-darwin
expected="$revision $target rustc-$compiler private-runtime-v2"

if [ "${1:-}" = --check ]; then
    [ -d "$out" ] || exit 0
    slice="$out/macos-arm64"
    if [ "$(cat "$stamp" 2>/dev/null || true)" = "$expected" ] &&
        [ -f "$slice/Headers/module.modulemap" ] && [ -f "$slice/Headers/tinyasr.h" ] &&
        [ "$(xcrun lipo -archs "$slice/libCTinyASR.a")" = arm64 ]; then
        exit 0
    fi
    echo "Missing or stale TinyASR components. Run ./macos/scripts/build-tinyasr.sh" >&2
    exit 1
fi

if [ "$(rustc --version 2>/dev/null | cut -d' ' -f2 || true)" != "$compiler" ]; then
    if ! command -v rustup >/dev/null || ! rustup run "$compiler" rustc --version >/dev/null 2>&1; then
        echo "TinyASR needs Rust $compiler. Run rustup toolchain install $compiler." >&2
        exit 1
    fi
    export RUSTUP_TOOLCHAIN="$compiler"
fi

mkdir -p "$root/build"
work="$(mktemp -d "$root/build/tinyasr.XXXXXX")"
trap 'rm -rf "$work"' EXIT
sourceRepo="${1:-}"
if [ -z "$sourceRepo" ]; then
    # The upstream models directory alone is over a gigabyte.
    sourceRepo="$work/source"
    git init -q "$sourceRepo"
    git -C "$sourceRepo" remote add origin https://github.com/dkaraush/tinyasr.git
    git -C "$sourceRepo" fetch --filter=blob:none --depth=1 origin "$revision"
    git -C "$sourceRepo" sparse-checkout init --cone
    git -C "$sourceRepo" sparse-checkout set src include
    git -C "$sourceRepo" checkout -q --detach FETCH_HEAD
fi

# Export the exact objects even with a dirty developer checkout.
export GIT_NO_LAZY_FETCH=1
git -C "$sourceRepo" show "$revision:Cargo.toml" > "$work/Cargo.toml"
mkdir "$work/src" "$work/headers"
git -C "$sourceRepo" archive "$revision:src" | tar -xf - -C "$work/src"
git -C "$sourceRepo" show "$revision:include/tinyasr.h" > "$work/headers/tinyasr.h"
cat > "$work/headers/module.modulemap" <<'MODULE'
module CTinyASR {
    header "tinyasr.h"
    export *
}
MODULE

cd "$work"
cargo build --offline --release --lib --features c-api --target "$target" --target-dir target
# FluidAudio also ships a static Rust standard library. Link TinyASR's
# copy privately into one object or both archives define rust_eh_personality.
# Xcode 27 ld(1), -r, -u and -exported_symbols_list, checked 2026-12-30.
symbols=()
for function in version load_file free lang_count lang file_new file_lang file_push file_finish file_next file_free; do
    echo "_tinyasr_$function" >> exports.txt
    symbols+=(-u "_tinyasr_$function")
done
xcrun ld -r -arch arm64 -platform_version macos 13.0 "$(xcrun --sdk macosx --show-sdk-version)" \
    -exported_symbols_list exports.txt "${symbols[@]}" "target/$target/release/libtinyasr.a" -o tinyasr.o
# strip(1) -S, Apple cctools, checked 2026-12-30. Remove references to
# temporary Rust archive members before the app's dSYM is produced.
xcrun strip -S tinyasr.o
xcrun nm -gUj tinyasr.o | sort > actual.txt
sort exports.txt | diff -u - actual.txt
xcrun libtool -static -o libCTinyASR.a tinyasr.o
xcrun xcodebuild -create-xcframework -library "$work/libCTinyASR.a" \
    -headers "$work/headers" -output "$work/TinyASR.xcframework"
# Check the linked ABI, independently of any locally installed models.
echo '#include "tinyasr.h"
int main(void) { return tinyasr_version() != 10; }' > check.c
xcrun clang -arch arm64 -Iheaders check.c libCTinyASR.a -o check
./check

rm -rf "$out" "$stamp"
mv TinyASR.xcframework "$out"
printf '%s\n' "$expected" > "$stamp"
# Force SwiftPM to re-evaluate the optional binary dependency.
touch "$root/JotCore/Package.swift"
echo "Built $out"
