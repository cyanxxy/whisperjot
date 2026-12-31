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

import CoreGraphics
import Foundation

/// Marker and poster for CGEvents we synthesize ourselves (⌘V, Return).
/// The event tap filters on `magic` so our own keystrokes never feed the
/// hotkey grammar or trip the accidental-chord guard.
public enum SyntheticEventTag {
    /// "JotUI" + arbitrary suffix — set via CGEventField.eventSourceUserData.
    public static let magic: Int64 = 0x4A4F_0001

    /// Posts a tagged synthetic key down/up pair with a 10 ms gap (zero-gap
    /// synthetic keystrokes are dedupe-prone in Chromium).
    @MainActor
    static func postKeystroke(_ keyCode: CGKeyCode, flags: CGEventFlags) async -> Bool {
        guard !Task.isCancelled, let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return false
        }
        for event in [down, up] {
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: magic)
        }
        // CGEvent.post(tap:), Apple reference, 2026-12-31. Once down is
        // posted, even cancellation must send the matching key-up.
        down.post(tap: .cghidEventTap)
        try? await Task.sleep(for: .milliseconds(10))
        up.post(tap: .cghidEventTap)
        return true
    }
}
