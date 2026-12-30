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

# Regenerates the Xcode project and builds the app (Debug).
#
# Works on a clean clone with no Apple account: Debug signs ad-hoc, so no
# certificate, team membership or provisioning profile is needed. To build
# under your own team, pass it through: build.sh DEVELOPMENT_TEAM=XXXXXXXXXX
#
# Why you would: an ad-hoc signature is just the binary's hash, so every
# rebuild is a new app to macOS. The login keychain asks for the API key again
# (twice — decrypt, then the item's partition list) and the Accessibility
# grant stops matching. A team-signed build is identified by team + bundle id,
# which survives rebuilds: one "Always Allow", one Accessibility switch, done.
# Any Apple ID works — a free Personal Team is enough (Xcode › Settings ›
# Accounts).
set -euo pipefail
cd "$(dirname "$0")/.."

signing=()
for arg in "$@"; do
  if [[ "$arg" == DEVELOPMENT_TEAM=?* ]]; then
    # project.yml pins Debug to ad-hoc ("-", Manual) so a clean clone builds
    # without an account; a team alone never overrode that, and the build
    # silently stayed ad-hoc. Command-line settings beat the config's.
    signing=(CODE_SIGN_STYLE=Automatic CODE_SIGN_IDENTITY="Apple Development" CODE_SIGNING_REQUIRED=YES
             -allowProvisioningUpdates)
  fi
done

# Said, not fatal: a Debug build checks the code, and any engine will do for it.
./scripts/build-transcribe.sh --check || true
xcodegen generate
# Some corporate-managed git configs set safe.bareRepository=explicit, which
# breaks SPM's bare clone cache.
# ARCHS on the command line, not only in project.yml: a setting there applies
# to Jot.xcodeproj, while JotCore builds as its own project in the graph and
# would still compile an x86_64 slice that nothing links.
./scripts/build-tinyasr.sh --check || true
exec env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all \
  xcodebuild build \
    -project Jot.xcodeproj \
    -scheme Jot \
    -configuration Debug \
    -destination 'platform=macOS,arch=arm64' \
    ARCHS=arm64 \
    -quiet ${signing[@]+"${signing[@]}"} "$@"
