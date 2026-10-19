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

    public init() {}

    public func capture(inserted: String, expectedPID: pid_t?, bundleID: String?) async -> Result<InsertionObservation, CaptureMiss> {
        guard !SecureInput.isActive else { return .failure(.secureInput) }
        guard let element = Self.focusedElement() else { return .failure(.noFocusedElement) }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success else { return .failure(.noFocusedElement) }
        // Same rule as insertion: the focus must still be in the app we
        // dictated into, or this is someone else's field.
        if let expectedPID, pid != expectedPID { return .failure(.otherApp) }
        guard Self.isReadableTextElement(element) else { return .failure(.notTextElement) }

        // Right after an insert the cursor sits just past the inserted text.
        // A selection, or a cursor too close to the start, means something
        // else happened in between — don't guess.
        guard let cursor = Self.selectedRange(of: element) else { return .failure(.noCursor) }
        guard cursor.length == 0 else { return .failure(.selection) }
        let length = inserted.utf16.count
        let start = cursor.location - length
        guard start >= 0 else { return .failure(.cursorBeforeText) }
        let before = min(EditLearner.contextRadius, start)
        guard let text = Self.string(in: element, range: NSRange(location: start - before, length: before + length)) else {
            return .failure(.unreadable)
        }
        // Prove the text is where we think it is. A paste that hasn't landed
        // yet, or an app that reformatted it, fails here and the caller retries
        // or gives up — a wrong location would diff against the wrong words.
        let units = Array(text.utf16)
        guard units.count == before + length, Array(units[before...]) == Array(inserted.utf16) else {
            return .failure(.textNotAtCursor)
        }
        return .success(InsertionObservation(
            pid: pid,
            bundleID: bundleID,
            element: AXElementRef(element),
            inserted: inserted,
            location: start,
            contextBefore: String(decoding: units[..<before], as: UTF16.self)
        ))
    }

    public func read(_ observation: InsertionObservation) async -> ObservedWindow? {
        guard !SecureInput.isActive, let element = observation.element?.element else { return nil }
        AXUIElementSetMessagingTimeout(element, Self.messagingTimeout)
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid == observation.pid else { return nil }
        // Also proves the element still exists: a closed window answers
        // kAXErrorInvalidUIElement here and the check is skipped.
        guard Self.isReadableTextElement(element) else { return nil }

        var range = observation.readRange()
        guard range.location >= 0 else { return nil }
        let total = Self.characterCount(of: element)
        var clipped = true
        if let total {
            guard total > range.location else { return nil }
            let end = min(NSMaxRange(range), total)
            clipped = end < total
            range.length = end - range.location
        }
        if let text = Self.string(in: element, range: range) {
            return ObservedWindow(text: text, isClipped: clipped)
        }
        // Unknown length and the padded read overshot: some apps reject a range
        // past the end instead of clamping. Try again without the trailing pad.
        guard total == nil else { return nil }
        range.length = observation.contextBefore.utf16.count + observation.inserted.utf16.count
        return Self.string(in: element, range: range).map { ObservedWindow(text: $0, isClipped: true) }
    }

    public func isFocused(_ observation: InsertionObservation) async -> Bool {
        guard let observed = observation.element?.element, let focused = Self.focusedElement() else { return false }
        return CFEqual(focused, observed)
    }

    // MARK: - AX primitives

    private static func focusedElement() -> AXUIElement? {
        // No timeout on `system`: on the system-wide element it is not this
        // call's timeout, it is the PROCESS's default for every element, and
        // AXInserter depends on that default being its 1.5s — a learner's 0.25s
        // landing mid-insert would time out the user's words. This one query
        // runs under that default; it is off the main actor, so a slow answer
        // only delays learning. Everything after it is bounded per element.
        let system = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef, CFGetTypeID(focused) == AXUIElementGetTypeID() else {
            return nil
        }
        let element = unsafeDowncast(focused as AnyObject, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        return element
    }

    /// Exists, and is not a password field. Checked by role AND subrole: apps
    /// disagree on which one carries AXSecureTextField.
    static func isReadableTextElement(_ element: AXUIElement) -> Bool {
        var roleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success else {
            return false
        }
        if (roleRef as? String) == kAXSecureTextFieldSubrole as String { return false }
        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           (subroleRef as? String) == kAXSecureTextFieldSubrole as String {
            return false
        }
        return true
    }

    static func selectedRange(of element: AXUIElement) -> CFRange? {
        rangeAttribute(kAXSelectedTextRangeAttribute, of: element)
    }

    static func rangeAttribute(_ attribute: String, of element: AXUIElement) -> CFRange? {
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &valueRef) == .success,
              let value = valueRef, CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        var range = CFRange()
        guard AXValueGetValue(unsafeDowncast(value as AnyObject, to: AXValue.self), .cfRange, &range) else { return nil }
        return range
    }

    static func characterCount(of element: AXUIElement) -> Int? {
        var countRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success else {
            return nil
        }
        return (countRef as? NSNumber)?.intValue
    }

    /// The text in `range` (UTF-16), preferring the parameterized attribute so
    /// the rest of the field never crosses the process boundary.
    static func string(in element: AXUIElement, range: NSRange) -> String? {
        guard range.location >= 0, range.length > 0 else { return nil }
        var cfRange = CFRange(location: range.location, length: range.length)
        if let parameter = AXValueCreate(.cfRange, &cfRange) {
            var resultRef: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(
                element, kAXStringForRangeParameterizedAttribute as CFString, parameter, &resultRef
            ) == .success, let text = resultRef as? String {
                return text
            }
        }
        // Fallback for apps without range reads: only a field we KNOW is small
        // (an unknown length is refused, never fetched to find out), sliced
        // here and the remainder dropped on the spot.
        guard let total = characterCount(of: element), total <= wholeValueCap else { return nil }
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success,
              let value = valueRef as? String else {
            return nil
        }
        let whole = value as NSString
        guard NSMaxRange(range) <= whole.length else { return nil }
        return whole.substring(with: range)
    }
}
