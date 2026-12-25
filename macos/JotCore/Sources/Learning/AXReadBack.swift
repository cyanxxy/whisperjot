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

/// The only AX code the learner runs, and it is deliberately narrow (§4.3):
/// it reads the focused element's cursor once at insertion, and later the
/// inserted range ± 20 characters of that SAME element. It never walks the AX
/// tree, never reads another element, and asks for the whole field's value
/// only when the app can't hand over a range and the field is small — then
/// slices locally and drops the rest.
///
/// Nonisolated on purpose: every call here is a cross-process round trip into
/// someone else's app, and these async methods run off the main actor so a
/// hung target stalls a background task, never the pill or the hotkey. Each
/// message to the target's element is also bounded by a short timeout, set on
/// that element alone (see `focusedElement`).
public struct AXReadBack: EditReading {
    /// Per AX message. Short: nothing is waiting on a learning read, and a
    /// target that slow is better skipped than queued behind.
    static let messagingTimeout: Float = 0.25
    /// The whole-value fallback is refused above this many characters.
    static let wholeValueCap = 4_000
    /// Extra UTF-16 units read past `inserted` to allow a trailing Return
    /// (`submitsAfterInsert`) plus optional auto-indent spaces/tabs.
    static let maxTrailingIndent = 16
    private static let maxTrailingSlack = maxTrailingIndent + 2

    struct MatchedInsertion: Equatable, Sendable {
        var location: Int
        var inserted: String
        var contextBefore: String
    }

    public init() {}

    public func capture(inserted: String, expectedPID: pid_t?, bundleID: String?) async -> Result<InsertionObservation, CaptureMiss> {
        guard !SecureInput.isActive else { return .failure(.secureInput) }
        guard let element = Self.focusedElement(), let pid = AXElement.pid(of: element) else {
            return .failure(.noFocusedElement)
        }
        // Same rule as insertion: the focus must still be in the app we
        // dictated into, or this is someone else's field.
        if let expectedPID, pid != expectedPID { return .failure(.otherApp) }
        guard AXElement.isReadableTextElement(element) else { return .failure(.notTextElement) }

        // Right after an insert the cursor sits just past the inserted text —
        // or one line break past it when "Press Return after inserting" is on.
        // A selection, or a cursor at the start, means something else happened
        // in between — don't guess.
        guard let cursor = AXElement.rangeAttribute(kAXSelectedTextRangeAttribute, of: element) else {
            return .failure(.noCursor)
        }
        guard cursor.length == 0 else { return .failure(.selection) }
        guard !inserted.isEmpty, cursor.location > 0 else { return .failure(.cursorBeforeText) }
        let readLength = min(cursor.location, inserted.utf16.count + EditLearner.contextRadius + Self.maxTrailingSlack)
        let readStart = cursor.location - readLength
        guard let text = AXElement.string(in: element, range: NSRange(location: readStart, length: readLength), wholeValueCap: Self.wholeValueCap) else {
            return .failure(.unreadable)
        }
        // Prove the text is where we think it is. A paste that hasn't landed
        // yet, or an app that reformatted it beyond smart typography, fails
        // here and the caller retries or gives up — a wrong location would
        // diff against the wrong words.
        guard text.utf16.count == readLength,
              let matched = Self.matchInserted(inserted: inserted, in: text, windowStart: readStart) else {
            return cursor.location < inserted.utf16.count ? .failure(.cursorBeforeText) : .failure(.textNotAtCursor)
        }
        return .success(InsertionObservation(
            pid: pid,
            bundleID: bundleID,
            element: AXElementRef(element),
            inserted: matched.inserted,
            location: matched.location,
            contextBefore: matched.contextBefore
        ))
    }

    /// Finds `inserted` immediately before the end of `windowText` (or right
    /// before a single trailing line break + optional auto-indent, when Return
    /// ran after insertion), tolerating macOS smart quotes, dashes and ellipsis.
    ///
    /// Returns the field's *actual* text at that span so later range reads and
    /// LCS anchors match what the app wrote (e.g. curly apostrophes stay anchors
    /// instead of looking like edits).
    static func matchInserted(inserted: String, in windowText: String, windowStart: Int) -> MatchedInsertion? {
        guard !inserted.isEmpty, !windowText.isEmpty else { return nil }
        let target = canonicalCharacters(of: inserted)
        guard !target.isEmpty else { return nil }

        var candidateEnds: [String.Index] = [windowText.endIndex]
        if let beforeBreak = indexBeforeTrailingReturn(in: windowText) {
            candidateEnds.append(beforeBreak)
        }

        for candidateEnd in candidateEnds {
            if let matchStart = matchSuffix(canonicalTarget: target, endingAt: candidateEnd, in: windowText) {
                let startOffset = windowText.utf16.distance(from: windowText.startIndex, to: matchStart)
                let prefixUnits = Array(windowText[..<matchStart].utf16)
                var contextStart = max(0, prefixUnits.count - EditLearner.contextRadius)
                // Never slice inside a UTF-16 surrogate pair (an emoji 20 units
                // before the cursor): String(decoding:as:) would replace a lone
                // low surrogate with U+FFFD and break prefix matching on re-read.
                if contextStart < prefixUnits.count, UTF16.isTrailSurrogate(prefixUnits[contextStart]) {
                    contextStart += 1
                }
                let contextBefore = String(
                    decoding: prefixUnits[contextStart...],
                    as: UTF16.self
                )
                return MatchedInsertion(
                    location: windowStart + startOffset,
                    inserted: String(windowText[matchStart..<candidateEnd]),
                    contextBefore: contextBefore
                )
            }
        }
        return nil
    }

    private static func indexBeforeTrailingReturn(in text: String) -> String.Index? {
        var idx = text.endIndex
        var indent = 0
        while idx > text.startIndex, indent < maxTrailingIndent {
            let prev = text.index(before: idx)
            let char = text[prev]
            if char == " " || char == "\t" {
                idx = prev
                indent += 1
            } else {
                break
            }
        }
        guard idx > text.startIndex else { return nil }
        let prev = text.index(before: idx)
        let char = text[prev]
        guard char == "\n" || char == "\r" || char == "\r\n" else { return nil }
        return prev
    }

    private static func matchSuffix(
        canonicalTarget: [Character],
        endingAt end: String.Index,
        in text: String
    ) -> String.Index? {
        var targetPos = canonicalTarget.count
        var idx = end
        while targetPos > 0, idx > text.startIndex {
            idx = text.index(before: idx)
            let piece = canonicalCharacters(for: text[idx])
            guard piece.count <= targetPos else { return nil }
            let start = targetPos - piece.count
            for offset in 0..<piece.count where canonicalTarget[start + offset] != piece[offset] {
                return nil
            }
            targetPos = start
        }
        return targetPos == 0 ? idx : nil
    }

    /// Normalizes Apple's automatic typographic substitutions (smart quotes,
    /// dashes, ellipsis) so Notes, Mail, Messages and Slack match what was
    /// inserted.
    private static func canonicalCharacters(of string: String) -> [Character] {
        var out: [Character] = []
        out.reserveCapacity(string.count)
        for char in string {
            out.append(contentsOf: canonicalCharacters(for: char))
        }
        return out
    }

    private static func canonicalCharacters(for char: Character) -> [Character] {
        switch char {
        case "\u{2018}", "\u{2019}": return ["'"]
        case "\u{201C}", "\u{201D}": return ["\""]
        case "\u{2013}", "\u{2014}": return ["-", "-"]
        case "\u{2026}": return [".", ".", "."]
        default: return [char]
        }
    }

    public func read(_ observation: InsertionObservation) async -> ObservedWindow? {
        guard !SecureInput.isActive, let element = observation.element?.element else { return nil }
        AXUIElementSetMessagingTimeout(element, Self.messagingTimeout)
        guard AXElement.pid(of: element) == observation.pid else { return nil }
        // Also proves the element still exists: a closed window answers
        // kAXErrorInvalidUIElement here and the check is skipped.
        guard AXElement.isReadableTextElement(element) else { return nil }

        var range = observation.readRange()
        guard range.location >= 0 else { return nil }
        let total = AXElement.characterCount(of: element)
        if let total {
            guard total > range.location else { return nil }
            let end = min(NSMaxRange(range), total)
            let clipped = end < total
            range.length = end - range.location
            return AXElement.string(in: element, range: range, wholeValueCap: Self.wholeValueCap)
                .map { ObservedWindow(text: $0, isClipped: clipped) }
        }
        if let text = AXElement.string(in: element, range: range, wholeValueCap: Self.wholeValueCap) {
            // If the app clamped the returned slice shorter than requested,
            // we reached the end of the field — not a clipped window edge.
            return ObservedWindow(text: text, isClipped: text.utf16.count >= range.length)
        }
        // Unknown length and the padded read overshot: some apps reject a range
        // past the end instead of clamping. Try without the trailing pad, then
        // shrink to the cursor if the user shortened the final word.
        let unpaddedLength = observation.contextBefore.utf16.count + observation.inserted.utf16.count
        if let text = AXElement.string(
            in: element, range: NSRange(location: range.location, length: unpaddedLength), wholeValueCap: Self.wholeValueCap
        ) {
            return ObservedWindow(text: text, isClipped: text.utf16.count >= unpaddedLength)
        }
        if let cursor = AXElement.rangeAttribute(kAXSelectedTextRangeAttribute, of: element) {
            let cursorLength = (cursor.location + cursor.length) - range.location
            if cursorLength > observation.contextBefore.utf16.count, cursorLength < unpaddedLength {
                // One unit past the cursor first. If it reads, the cursor is not at
                // the end of the field and may sit inside a word, whose first half
                // must not be learned as the user's spelling.
                let past = NSRange(location: range.location, length: cursorLength + 1)
                if let text = AXElement.string(in: element, range: past, wholeValueCap: Self.wholeValueCap),
                   text.utf16.count > cursorLength {
                    return ObservedWindow(text: text, isClipped: true)
                }
                if let text = AXElement.string(
                    in: element, range: NSRange(location: range.location, length: cursorLength), wholeValueCap: Self.wholeValueCap
                ) {
                    return ObservedWindow(text: text, isClipped: false)
                }
            }
        }
        return nil
    }

    public func isFocused(_ observation: InsertionObservation) async -> Bool {
        guard let observed = observation.element?.element, let focused = Self.focusedElement() else { return false }
        return CFEqual(focused, observed)
    }

    private static func focusedElement() -> AXUIElement? {
        // No timeout on `system`: on the system-wide element it sets the
        // PROCESS's default, and AXInserter depends on that being 1.5s.
        AXElement.elementAttribute(
            kAXFocusedUIElementAttribute, of: AXUIElementCreateSystemWide(), timeout: messagingTimeout
        )
    }
}
