#!/bin/bash
# Copyright 2026 Mansour Damanpak. Licensed under Apache-2.0.
# Offline. Arguments are a local tinyasr checkout and a directory of .gz files.
set -euo pipefail
if [ "$#" -ne 2 ] && { [ "$#" -ne 3 ] || [[ "$3" != --speech && "$3" != --swift ]]; }; then
    echo "usage: $0 TINYASR_CHECKOUT COMPRESSED_MODELS_DIR [--speech | --swift]" >&2
    exit 2
fi
revision=c2e03f26442ab2e4b9e14c3919a85eede2f86d84
work="$(mktemp -d "${TMPDIR:-/tmp}/tinyasr-probe.XXXXXX")"
trap 'rm -rf "$work"' EXIT
# Only compile the reviewed sources. A dirty checkout must not change the result.
export GIT_NO_LAZY_FETCH=1
git -C "$1" show "$revision:Cargo.toml" > "$work/Cargo.toml"
for dir in src include; do
    mkdir "$work/$dir"
    git -C "$1" archive "$revision:$dir" | tar -xf - -C "$work/$dir"
done
models="$2"

check_file() {
    local file="$1"
    if [ "$(wc -c < "$file")" -ne "$2" ] || [ "$(shasum -a 256 < "$file" | cut -d' ' -f1)" != "$3" ]; then
        echo "Size or digest mismatch: $file" >&2
        exit 1
    fi
}

# TelegramMessenger/TinyASR 0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239, 2026-12-30.
unpack() {
    check_file "$models/$1.gz" "$2" "$3"
    gzip -dc "$models/$1.gz" > "$work/$1"
    check_file "$work/$1" "$4" "$5"
}
unpack en-ru-uk.tzf 33400935 5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53 \
    38257705 78ab8bfdf294829dcc804ec9403283bb9ce4e69483ea59812c49ea5934b7ee69
unpack fa.tzf 35815690 88dce8f9af55e337f325834222808017fe5764a35e5a8ac52375b4779808e71f \
    40114515 a80a02ad9ebf8d07b44ab748f7117a76406dab060b4db24d919095e4aab18d8e
unpack silero_vad.onnx 1936861 4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13 \
    2204103 f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31

(cd "$work" && cargo build --offline --release --lib --features c-api --target-dir target)
cc -std=c11 -Wall -Wextra -Werror -I "$work/include" "$(dirname "$0")/tinyasr.c" \
    "$work/target/release/libtinyasr.a" -o "$work/probe"
(cd "$work" && ./probe)
if [ "$#" -eq 3 ]; then
    python3 "$(dirname "$0")/speech.py" "$work"
fi
if [ "${3:-}" = --swift ]; then
    repo="$(cd "$(dirname "$0")/../.." && pwd)"
    test -d "$repo/macos/build/TinyASR.xcframework" || {
        echo "Build the Mac decoder with ./macos/scripts/build-tinyasr.sh first." >&2
        exit 1
    }
    "$repo/macos/scripts/build-tinyasr.sh" --check
    cp "$models/en-ru-uk.tzf.gz" "$models/silero_vad.onnx.gz" "$work/"
    export JOT_TINYASR_FIXTURES="$work"
    unset JOT_E2E JOT_E2E_CAF JOT_WRITE_VECTORS
    "$repo/macos/scripts/test.sh" --filter 'TinyASR|TranscriptionTargetTests'
fi
