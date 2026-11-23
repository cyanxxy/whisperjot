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

# Builds an app: ./scripts/build.sh macos [xcodebuild settings…] | windows
set -euo pipefail
cd "$(dirname "$0")/.."

target="${1:-}"
[ $# -gt 0 ] && shift
case "$target" in
  macos) exec ./macos/scripts/build.sh "$@" ;;
  windows)
    dotnet="$(command -v dotnet || true)"
    [ -z "$dotnet" ] && [ -x "$HOME/.dotnet/dotnet" ] && dotnet="$HOME/.dotnet/dotnet"
    [ -z "$dotnet" ] && { echo "dotnet not found: install the .NET 10 SDK (https://dot.net)" >&2; exit 1; }
    # A build to check the code with; windows/scripts/build.ps1 makes the app people run.
    solution=WhisperJot.Portable.slnf # the WinUI app builds only on Windows
    case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) solution=WhisperJot.slnx ;; esac
    cd windows && exec "$dotnet" build "$solution" -c Debug -p:AllowNoLocalEngine=true "$@"
    ;;
  *) echo "usage: $0 macos|windows" >&2; exit 2 ;;
esac
