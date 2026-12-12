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

import ApplicationServices
import Foundation

/// Reads what ScreenVocabulary picks hints from: the focused window's title
/// and the text on screen in the focused element of the app being dictated
/// into. Nothing else — no tree walk, no other window, no other app — and
/// never a password field or anything while secure input is on.
///
/// Bounded twice: each AX message has a short timeout (a hung app costs a
/// missing hint, never a late dictation), and at most `maxCharacters` cross
/// the process boundary. A terminal's scrollback can be megabytes; what is on
/// screen, or the stretch before the cursor, is what the user is talking about.
/// The text lives in memory only for as long as ScreenVocabulary reads it.
public struct ScreenTextReader: Sendable {
    static let messagingTimeout: Float = 0.25
    static let maxCharacters = 6_000

    public init() {}

    public func read(pid: pid_t) async -> String? {
        guard !SecureInput.isActive else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, Self.messagingTimeout)
        var parts: [String] = []
        if let window = AXElement.elementAttribute(kAXFocusedWindowAttribute, of: app, timeout: Self.messagingTimeout),
           let title = AXElement.stringAttribute(kAXTitleAttribute, of: window), !title.isEmpty {
            parts.append(title)
        }
        if let focused = AXElement.elementAttribute(kAXFocusedUIElementAttribute, of: app, timeout: Self.messagingTimeout),
           AXElement.isReadableTextElement(focused),
           let text = Self.visibleText(of: focused) {
            parts.append(text)
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    /// The visible range when the app reports one (terminals and text views
    /// do), else the stretch leading up to the cursor.
    private static func visibleText(of element: AXUIElement) -> String? {
        if let visible = AXElement.rangeAttribute(kAXVisibleCharacterRangeAttribute, of: element), visible.length > 0 {
            // Keep the end: the newest lines sit at the bottom of a terminal.
            let length = min(visible.length, maxCharacters)
            let range = NSRange(location: visible.location + visible.length - length, length: length)
            if let text = AXElement.string(in: element, range: range, wholeValueCap: AXReadBack.wholeValueCap) { return text }
        }
        guard let cursor = AXElement.rangeAttribute(kAXSelectedTextRangeAttribute, of: element), cursor.location >= 0 else { return nil }
        let start = max(0, cursor.location - maxCharacters * 3 / 4)
        let total = AXElement.characterCount(of: element)
        var length = maxCharacters
        if let total {
            length = min(length, total - start)
        }
        guard length > 0 else { return nil }
        if let text = AXElement.string(in: element, range: NSRange(location: start, length: length), wholeValueCap: AXReadBack.wholeValueCap) {
            return text
        }
        // Unknown length and the 6,000-char read overshot: retry clamped to the cursor.
        guard total == nil else { return nil }
        let clamped = cursor.location - start
        guard clamped > 0 else { return nil }
        return AXElement.string(in: element, range: NSRange(location: start, length: clamped), wholeValueCap: AXReadBack.wholeValueCap)
    }
}
