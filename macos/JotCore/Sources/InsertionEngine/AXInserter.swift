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
import ApplicationServices
import Darwin
import Foundation

/// Tier 1: direct Accessibility insertion at the cursor — no clipboard involved.
///
/// Verification is mandatory: Electron apps report AX set success without
/// inserting (Electron #36337/#37465). We verify by comparing the element's value
/// before and after — substitution-proof (smart quotes) and lie-proof: if the
/// value didn't change, the insert didn't happen and the ladder falls through.
@MainActor
public enum AXInserter {
    public enum Result: Equatable {
        case landed
        /// AX couldn't do it here — the paste tier is still appropriate.
        case notPossible
        /// The focused element belongs to a different app than the target (a
        /// launcher panel holding the keys). The ⌘V goes where the keys are.
        case focusElsewhere
        /// Nobody could say who owns keyboard focus. The ⌘V still goes where
        /// the keys are.
        case focusUnknown
        /// The focused element is a password field. Same treatment as system
        /// secure input: no insert, no paste, no clipboard.
        case secureField
    }

    /// A target that takes longer than this to answer the SET is slow enough
    /// that an unchanged read-back needs longer before it proves anything.
    static let slowSetThreshold: TimeInterval = 0.5

    /// Read-back checks after a quick SET (40 ms apart) and after a slow or
    /// timed-out one (100 ms apart, about a second): a slow app may still be
    /// applying the insert, and a ⌘V on top would DOUBLE it (audit #9).
    static let quickChecks = 3
    static let patientChecks = 10

    /// Fields that said "inserted" and changed nothing.
    private static var falseReporters = FieldMemory()

    public static func insert(_ text: String, targetPID: pid_t?, bundleID: String?) async -> Result {
        let forcePaste = bundleID.map { AppQuirks.forcePaste.contains($0) } ?? false
        // The Chromium a11y wake now happens at session START (AccessibilityWaker),
        // so it never blocks the user's wait for their words.
        let system = AXUIElementCreateSystemWide()
        // A hung target would park this @MainActor call until the system default
        // messaging timeout (seconds), stalling the pill, the status item and the
        // hotkey intent stream behind it. Bound it — a target that can't answer
        // in 1.5s is demoted instead of freezing the app. A timed-out SET gets
        // a patient read-back before any ⌘V: it may have landed (audit #9).
        AXUIElementSetMessagingTimeout(system, 1.5)
        guard let element = AXElement.elementAttribute(kAXFocusedUIElementAttribute, of: system) else {
            // Some apps (several terminals among them) never answer for a
            // focused element. Fall back to the focused APPLICATION — enough
            // to tell the target from a launcher panel that stole the keys.
            let focusedAppPID = AXElement.elementAttribute(kAXFocusedApplicationAttribute, of: system)
                .flatMap(AXElement.pid(of:))
            return focusFetchFailedVerdict(
                focusedAppPID: focusedAppPID,
                targetPID: targetPID,
                forcePaste: forcePaste
            )
        }

        // Never write into secure fields — and never paste into one either.
        // Checked before focus ownership so a password field in another app
        // isn't pasted into via `.focusElsewhere`.
        if AXElement.isSecureTextField(element) {
            Log.insertion.warning("AXInserter: focused element is a secure text field — refusing")
            return .secureField
        }

        // The system-wide focused element must belong to the app the user was
        // dictating into — not whatever stole focus a frame ago (audit L24).
        // Runs BEFORE the force-paste shortcut: Spotlight/Raycast/Alfred are
        // non-activating panels, so the frontmost app still reads as the
        // terminal while the keys go to the launcher.
        if let targetPID, let elementPID = AXElement.pid(of: element), elementPID != targetPID {
            let owner = bundleIdentifier(ofPID: elementPID)
            let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            if !ownsFocus(elementOwnerBundleID: owner, frontmostPID: frontPID, targetPID: targetPID) {
                Log.insertion.info("AXInserter: focused element belongs to a different app — pasting where the keys are")
                return .focusElsewhere
            }
            Log.insertion.info("AXInserter: focus is in a view service hosted by the target — treating as the target")
        }

        // Terminals: no editable AX text element — go straight to paste
        // (focus ownership was proven above).
        if forcePaste { return .notPossible }

        // This field has lied before: paste now rather than spend the read-back
        // finding out again. By field, not by app, because the next field over
        // in the same browser may insert honestly.
        if falseReporters.contains(element) {
            Log.insertion.info("AXInserter: this field reported a false insert before — straight to paste")
            return .notPossible
        }

        // Readable value is the precondition for verification; without it we cannot
        // prove the insert landed, so we fall to paste rather than risk a double.
        guard let before = AXElement.stringAttribute(kAXValueAttribute, of: element) else { return .notPossible }

        var settable = DarwinBoolean(false)
        AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable)
        guard settable.boolValue else { return .notPossible }
        let selectedBefore = AXElement.rangeAttribute(kAXSelectedTextRangeAttribute, of: element)
        func verdictNow() -> Result {
            let verdict = readBackVerdict(before: before, after: AXElement.stringAttribute(kAXValueAttribute, of: element))
            guard verdict == .notPossible,
                  replacedItselfWithTheSameText(
                      selectedBefore, by: text,
                      selectedNow: AXElement.rangeAttribute(kAXSelectedTextRangeAttribute, of: element)
                  )
            else { return verdict }
            return .landed
        }
        let setStarted = Date()
        let setResult = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFTypeRef)
        let setSeconds = Date().timeIntervalSince(setStarted)
        // A timeout (.cannotComplete) means the target never answered — it may
        // still apply the insert, so it gets the patient read-back too. Every
        // other error is a clean refusal.
        guard setResult == .success || setResult == .cannotComplete else { return .notPossible }

        // Some apps (web content, async editors) update the AX value a beat
        // late; re-check before falling to paste — a false negative here would
        // DOUBLE-insert (AX landed + ⌘V lands again; audit #9). Poll rather than
        // sleep the full budget: most apps answer on the first step.
        let patient = setResult == .cannotComplete || setSeconds >= slowSetThreshold
        let (checks, step): (Int, UInt64) = patient ? (patientChecks, 100_000_000) : (quickChecks, 40_000_000)
        var verdict = verdictNow()
        var check = 0
        while verdict == .notPossible && check < checks {
            // A dispatched write may still have landed. Never learn a
            // false reporter from a read-back cut short by sleep or quit.
            do { try await Task.sleep(nanoseconds: step) } catch { return verdictNow() }
            verdict = verdictNow()
            check += 1
        }
        if verdict == .notPossible {
            Log.insertion.info("AXInserter: value unchanged after re-check — falling to paste")
            // A slow answer says the app was busy, not that the field lies.
            if !patient { falseReporters.remember(element) }
        }
        return verdict
    }

    /// The last few fields worth remembering. Two references to the same field
    /// are equal however each was obtained; one the app rebuilds is simply new.
    struct FieldMemory {
        static let capacity = 16
        private var fields: [AXUIElement] = []

        func contains(_ field: AXUIElement) -> Bool {
            fields.contains { CFEqual($0, field) }
        }

        mutating func remember(_ field: AXUIElement) {
            guard !contains(field) else { return }
            fields.append(field)
            if fields.count > Self.capacity { fields.removeFirst() }
        }
    }

    // MARK: - Decisions (pure, unit-tested)

    /// Focus belongs to someone other than the target pid. Still the target
    /// if it's one of AppKit's out-of-process panels (the save panel runs in
    /// its own process but is a sheet on the target's window) AND the target
    /// is still frontmost — a view service can't be frontmost itself, and
    /// another app's panel would have made THAT app frontmost.
    static func ownsFocus(elementOwnerBundleID: String?, frontmostPID: pid_t?, targetPID: pid_t) -> Bool {
        guard let elementOwnerBundleID, AppQuirks.hostedViewServices.contains(elementOwnerBundleID) else {
            return false
        }
        return frontmostPID == targetPID
    }

    /// The focused element couldn't be fetched. Ownership can still be told
    /// from the focused application; terminals, whose AX is known to be thin,
    /// are the target even when that fails too. The verdict only names the
    /// case: every one of them ends in a paste where the keys are.
    static func focusFetchFailedVerdict(focusedAppPID: pid_t?, targetPID: pid_t?, forcePaste: Bool) -> Result {
        guard let targetPID else { return .notPossible }
        if let focusedAppPID {
            if focusedAppPID != targetPID {
                Log.insertion.info("AXInserter: focused app is not the target — pasting where the keys are")
                return .focusElsewhere
            }
            return .notPossible
        }
        if forcePaste { return .notPossible }
        Log.insertion.info("AXInserter: focus owner unknown — pasting where the keys are")
        return .focusUnknown
    }

    /// After the SET: a changed value is proof it landed. A value that stopped
    /// being readable is trusted as landed too: a ⌘V on top could double the
    /// insert, and History keeps the text either way. An unchanged value is the
    /// Electron lie (paste is right) — the caller re-checks it first, longer
    /// when the SET was slow.
    static func readBackVerdict(before: String, after: String?) -> Result {
        guard let after else { return .landed }
        return after != before ? .landed : .notPossible
    }

    /// Dictating "hello" over a selected "hello" changes nothing in the value,
    /// which read as a field that lied, and the paste then typed it twice. The
    /// selection tells: it was the text, and the cursor now stands after it.
    static func replacedItselfWithTheSameText(_ selected: CFRange?, by text: String, selectedNow: CFRange?) -> Bool {
        guard let selected, let selectedNow, selected.length > 0 else { return false }
        return selectedNow.length == 0 && selectedNow.location == selected.location + text.utf16.count
    }

    // MARK: - Plumbing

    /// XPC view services aren't always registered as running applications,
    /// so fall back to the bundle that contains the executable.
    private static func bundleIdentifier(ofPID pid: pid_t) -> String? {
        if let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier {
            return id
        }
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        // The call returns the byte count, which is what bounds the path;
        // `String(cString:)` scanned for the NUL instead and is deprecated.
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        var url = URL(fileURLWithPath: String(decoding: buffer.prefix(Int(length)), as: UTF8.self))
        while url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
            if ["xpc", "app", "appex"].contains(url.pathExtension) {
                return Bundle(url: url)?.bundleIdentifier
            }
        }
        return nil
    }
}
