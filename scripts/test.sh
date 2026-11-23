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

# Runs the test suites: ./scripts/test.sh [macos|windows|all] (default: all).
#
# "windows" runs the WhisperJot.Core tests, which build and pass on any OS, and
# compiles the Windows projects: all of them on Windows, everything but the
# WinUI app elsewhere (the platform projects build anywhere, run on Windows).
# On macOS, "all" also replays the shared vectors against the Swift oracle.
set -euo pipefail
cd "$(dirname "$0")/.."

run_windows() {
  local dotnet
  dotnet="$(command -v dotnet || true)"
  [ -z "$dotnet" ] && [ -x "$HOME/.dotnet/dotnet" ] && dotnet="$HOME/.dotnet/dotnet"
  if [ -z "$dotnet" ]; then
    echo "dotnet not found: install the .NET 10 SDK (https://dot.net)" >&2
    exit 1
  fi
  # The WinUI app's XAML compiler runs only on Windows; elsewhere the portable
  # filter builds everything else.
  local solution=WhisperJot.Portable.slnf
  case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) solution=WhisperJot.slnx ;; esac
  # The suites need no on-device engine, so neither does a PC that only runs them.
  (cd windows && "$dotnet" build "$solution" -p:AllowNoLocalEngine=true && "$dotnet" test --solution "$solution" --no-build)
}

case "${1:-all}" in
  macos) ./macos/scripts/test.sh ;;
  windows) run_windows ;;
  all)
    if [ "$(uname)" = "Darwin" ]; then ./macos/scripts/test.sh; fi
    run_windows
    ;;
  *) echo "usage: $0 [macos|windows|all]" >&2; exit 2 ;;
esac
