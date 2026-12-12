// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import AppKit
import Foundation

/// Advises on system settings that conflict with using fn/Globe as the dictation key.
///
/// The fn key's short-press action (emoji picker / input switch / macOS Dictation) is
/// handled at the IOHID layer and CANNOT be blocked by an event tap — the only fix is
/// System Settings → Keyboard → "Press 🌐 key to" → "Do Nothing" (research:
/// macos-architecture.md §a).
public enum FnUsageAdvisor {
    /// True unless System Settings → Keyboard → "Press 🌐 key to" is set to
    /// "Do Nothing" (`AppleFnUsageType == 0`). Missing pref defaults to the
    /// OS emoji/input action, which conflicts with using fn as the dictation key.
    public static var globeKeyConflictsWithFn: Bool {
        (CFPreferencesCopyAppValue("AppleFnUsageType" as CFString, "com.apple.HIToolbox" as CFString) as? Int) != 0
    }

    /// Deep link to the Keyboard pane where "Press 🌐 key to" lives.
    public static func openKeyboardSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    /// Karabiner-Elements' virtual HID driver grabs fn before our tap — warn the user.
    public static func karabinerIsPresent() -> Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier?.hasPrefix("org.pqrs.Karabiner") == true
        } || FileManager.default.fileExists(atPath: "/Applications/Karabiner-Elements.app")
    }
}
