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

"""Inspect Inno's per-user registration on a disposable Windows release runner."""

import json
import os
from pathlib import Path
import sys

IDENTITY = json.loads((Path(__file__).resolve().parents[2] / "shared/identity.json").read_text(encoding="utf-8"))
SCHEME = IDENTITY["urlScheme"]
NAME = IDENTITY["displayName"]
RUN = r"Software\Microsoft\Windows\CurrentVersion\Run"
CLASSES = r"Software\Classes"
SDK_APPS = "Software\\Microsoft\\WindowsAppRuntimeApplications\\"


def value(reg, path, name):
    try:
        with reg.OpenKey(reg.HKEY_CURRENT_USER, path) as key:
            return reg.QueryValueEx(key, name)[0]
    except FileNotFoundError:
        return None


def installed(reg, app):
    # WindowsAppSDK v2.7.0 AppLifecycle/Association.cpp and ActivationRegistrationManager.cpp,
    # checked 2026-12-30. Follow RegisteredApplications rather than guessing the path hash
    # or spelling of the capabilities subkey. The scheme itself has no open command.
    if value(reg, fr"{CLASSES}\{SCHEME}", "URL Protocol") is None:
        raise RuntimeError(f"Missing URL protocol marker for {SCHEME}")
    with reg.OpenKey(reg.HKEY_CURRENT_USER, r"Software\RegisteredApplications") as apps:
        paths = [reg.EnumValue(apps, i)[1] for i in range(reg.QueryInfoKey(apps)[1])]
    handlers = []
    commands = {f'{exe} "----ms-protocol:%1"'.casefold() for exe in (app, f'"{app}"')}
    for path in paths:
        if not isinstance(path, str) or not path.casefold().startswith(SDK_APPS.casefold()):
            continue
        associations = path + r"\UrlAssociations"
        prog_id = value(reg, associations, SCHEME)
        if prog_id:
            command = value(reg, fr"{CLASSES}\{prog_id}\shell\open\command", "")
            if command and command.casefold() in commands:
                handlers.append((associations, prog_id))
    if len(handlers) != 1:
        raise RuntimeError(f"Expected one {SCHEME} handler targeting the installed executable")

    # Microsoft Learn, Run and RunOnce Registry Keys (2026-12-30). Reproduce
    # LaunchAtSignIn's opt-in without opening the app or starting dictation.
    if value(reg, RUN, NAME) is not None:
        raise RuntimeError("Unexpected existing sign-in entry")
    with reg.CreateKey(reg.HKEY_CURRENT_USER, RUN) as run:
        reg.SetValueEx(run, NAME, 0, reg.REG_SZ, f'"{app}"')
    if value(reg, RUN, NAME) != f'"{app}"':
        raise RuntimeError("Failed to seed the sign-in entry")
    return handlers[0]


def removed(reg, associations, prog_id):
    # The SDK removes the handler and ProgID, leaving the shared scheme marker.
    if value(reg, associations, SCHEME) is not None:
        raise RuntimeError("URL association survived uninstall")
    try:
        with reg.OpenKey(reg.HKEY_CURRENT_USER, fr"{CLASSES}\{prog_id}"):
            raise RuntimeError("Protocol ProgID survived uninstall")
    except FileNotFoundError:
        pass
    if value(reg, RUN, NAME) is not None:
        raise RuntimeError("Sign-in entry survived uninstall")


if __name__ == "__main__":
    if os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted" or sys.platform != "win32":
        sys.exit("Requires a disposable GitHub-hosted Windows runner.")
    import winreg

    if sys.argv[1] == "installed":
        # Pass the exact registration back to the same step for the removal check.
        sys.stdout.write("\n".join(installed(winreg, sys.argv[2])) + "\n")
    elif sys.argv[1] == "removed":
        removed(winreg, *sys.argv[2:])
    else:
        sys.exit("Expected installed or removed.")
