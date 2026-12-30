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
/// missing hint, never a late dictation), and at most `maxCharacters` UTF-16
/// units reach the hint collector, including the separator. A terminal's
/// scrollback can be megabytes, so prefer what is on screen or near the cursor.
/// The text lives in memory only for as long as ScreenVocabulary reads it.
public struct ScreenTextReader: Sendable {
    static let messagingTimeout: Float = 0.25
    static let maxCharacters = 6_000

    public init() {}

    public func read(pid: pid_t) async -> String? {
        guard !SecureInput.isActive else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, Self.messagingTimeout)
        let window = AXElement.elementAttribute(kAXFocusedWindowAttribute, of: app, timeout: Self.messagingTimeout)
        let title = Self.usableTitle(window.flatMap { AXElement.stringAttribute(kAXTitleAttribute, of: $0) })
        let remaining = Self.maxCharacters - (title.map { $0.utf16.count + 1 } ?? 0)
        guard !SecureInput.isActive else { return nil }
        guard remaining > 0,
              let focused = AXElement.elementAttribute(kAXFocusedUIElementAttribute, of: app, timeout: Self.messagingTimeout),
              AXElement.isReadableTextElement(focused) else { return title }
        guard !SecureInput.isActive else { return nil }
        let text = Self.visibleText(of: focused, limit: remaining)
        guard !SecureInput.isActive else { return nil }
        guard let text, !text.isEmpty, text.utf16.count <= remaining else { return title }
        return title.map { $0 + "\n" + text } ?? text
    }

    // Apple's AXAttributeConstants.h and String.utf16, checked 2026-12-30.
    // AXTitle arrives whole. Dropping an oversized title avoids turning a
    // clipped URL or credential into a plausible hint.
    static func usableTitle(_ title: String?) -> String? {
        guard let title, !title.isEmpty, title.utf16.count <= maxCharacters else { return nil }
        return title
    }

    /// The visible range when the app reports one (terminals and text views
    /// do), else the stretch leading up to the cursor.
    private static func visibleText(of element: AXUIElement, limit: Int) -> String? {
        let wholeValueCap = min(AXReadBack.wholeValueCap, limit)
        if let visible = AXElement.rangeAttribute(kAXVisibleCharacterRangeAttribute, of: element),
           visible.location >= 0, visible.length > 0, visible.length <= Int.max - visible.location {
            // Keep the end: the newest lines sit at the bottom of a terminal.
            let length = min(visible.length, limit)
            let range = NSRange(location: visible.location + visible.length - length, length: length)
            if let text = AXElement.string(in: element, range: range, wholeValueCap: wholeValueCap) { return text }
        }
        guard let cursor = AXElement.rangeAttribute(kAXSelectedTextRangeAttribute, of: element), cursor.location >= 0 else { return nil }
        let start = max(0, cursor.location - limit * 3 / 4)
        let total = AXElement.characterCount(of: element)
        var length = limit
        if let total {
            guard total >= start else { return nil }
            length = min(length, total - start)
        }
        guard length > 0, length <= Int.max - start else { return nil }
        if let text = AXElement.string(in: element, range: NSRange(location: start, length: length), wholeValueCap: wholeValueCap) {
            return text
        }
        // Unknown length and the requested range overshot: retry clamped to the cursor.
        guard total == nil else { return nil }
        let clamped = cursor.location - start
        guard clamped > 0 else { return nil }
        return AXElement.string(in: element, range: NSRange(location: start, length: clamped), wholeValueCap: wholeValueCap)
    }
}
