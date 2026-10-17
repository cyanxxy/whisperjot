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
        /// PROVEN focus theft: the focused element belongs to a different app.
        /// A blind ⌘V would paste the transcript into the thief.
        case focusElsewhere
        /// Nobody could say who owns keyboard focus. Without that, a ⌘V is
        /// blind — clipboard + chip instead.
        case focusUnknown
        /// The focused element is a password field. Same treatment as system
        /// secure input: no insert, no paste, no clipboard.
        case secureField
        /// The SET may have gone through (it reported success or timed out)
        /// but we couldn't prove it either way. A ⌘V now could DOUBLE-insert
        /// (audit #9) — clipboard + chip instead.
        case unverified
    }

    /// A target that takes longer than this to answer the SET is slow enough
    /// that an unchanged read-back is no proof the insert didn't happen.
    static let slowSetThreshold: TimeInterval = 0.5

    public static func insert(_ text: String, targetPID: pid_t?, bundleID: String?) async -> Result {
        let forcePaste = bundleID.map { AppQuirks.forcePaste.contains($0) } ?? false
        // The Chromium a11y wake now happens at session START (AccessibilityWaker),
        // so it never blocks the user's wait for their words.
        let system = AXUIElementCreateSystemWide()
        // A hung target would park this @MainActor call until the system default
        // messaging timeout (seconds), stalling the pill, the status item and the
        // hotkey intent stream behind it. Bound it — a target that can't answer
        // in 1.5s is demoted instead of freezing the app. A timed-out SET is
        // never followed by ⌘V (`.unverified`): it may have landed (audit #9).
        AXUIElementSetMessagingTimeout(system, 1.5)
        var focusedRef: CFTypeRef?
        let fetched = AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focusedRef)
        guard fetched == .success, let focused = focusedRef, CFGetTypeID(focused) == AXUIElementGetTypeID() else {
            // Some apps (several terminals among them) never answer for a
            // focused element. Fall back to the focused APPLICATION — enough
            // to tell the target from a launcher panel that stole the keys.
            return focusFetchFailedVerdict(
                focusedAppPID: focusedApplicationPID(system),
                targetPID: targetPID,
                forcePaste: forcePaste
            )
        }
        let element = unsafeDowncast(focused as AnyObject, to: AXUIElement.self)

        // The system-wide focused element must belong to the app the user was
        // dictating into — not whatever stole focus a frame ago (audit L24).
        // Runs BEFORE the force-paste shortcut: Spotlight/Raycast/Alfred are
        // non-activating panels, so the frontmost app still reads as the
        // terminal while the keys go to the launcher.
        if let targetPID {
            var elementPID: pid_t = 0
            if AXUIElementGetPid(element, &elementPID) == .success, elementPID != targetPID {
                let owner = bundleIdentifier(ofPID: elementPID)
                let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                if !ownsFocus(elementOwnerBundleID: owner, frontmostPID: frontPID, targetPID: targetPID) {
                    Log.insertion.info("AXInserter: focused element belongs to a different app — chip, never blind paste")
                    return .focusElsewhere
                }
                Log.insertion.info("AXInserter: focus is in a view service hosted by the target — treating as the target")
            }
        }

        // Never write into secure fields — and never paste into one either:
        // not every password field turns on system secure input. AppKit
        // reports it as a subrole of AXTextField; some toolkits as the role.
        if stringAttribute(kAXRoleAttribute, of: element) == kAXSecureTextFieldSubrole
            || stringAttribute(kAXSubroleAttribute, of: element) == kAXSecureTextFieldSubrole {
            Log.insertion.warning("AXInserter: focused element is a secure text field — refusing")
            return .secureField
        }

        // Terminals: no editable AX text element — go straight to paste
        // (focus ownership was proven above).
        if forcePaste { return .notPossible }

        // Readable value is the precondition for verification; without it we cannot
        // prove the insert landed, so we fall to paste rather than risk a double.
        guard let before = stringValue(of: element) else { return .notPossible }

        var settable = DarwinBoolean(false)
        AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable)
        guard settable.boolValue else { return .notPossible }
        let setStarted = Date()
        let setResult = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFTypeRef)
        let setSeconds = Date().timeIntervalSince(setStarted)
        guard setResult == .success else {
            return setFailedVerdict(setResult)
        }

        var after = stringValue(of: element)
        var landed = after != nil && after != before
        if !landed {
            // Some apps (web content, async editors) update the AX value a beat
            // late; re-check before falling to paste — a false negative here
            // would DOUBLE-insert (AX landed + ⌘V lands again; audit #9). Poll
            // rather than sleep the full budget: most apps answer on the first
            // step, and only the slow ones pay the rest.
            for _ in 0..<3 {
                try? await Task.sleep(nanoseconds: 40_000_000)
                after = stringValue(of: element)
                landed = after != nil && after != before
                if landed { break }
            }
        }
        let verdict = readBackVerdict(before: before, after: after, setSeconds: setSeconds)
        switch verdict {
        case .notPossible:
            Log.insertion.info("AXInserter: set reported success but value unchanged after re-check — falling to paste")
        case .unverified:
            Log.insertion.info("AXInserter: set reported success but read-back was unavailable or slow — clipboard, no second insert")
        default:
            break
        }
        return verdict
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

    /// The focused element couldn't be fetched. Ownership can still be proven
    /// from the focused application; if THAT fails too, only force-paste apps
    /// (terminals whose AX is known to be thin) keep the paste rung, guarded
    /// by the coordinator's frontmost re-check. Anything else gets the chip:
    /// focus we can't attribute is focus we must not ⌘V into.
    static func focusFetchFailedVerdict(focusedAppPID: pid_t?, targetPID: pid_t?, forcePaste: Bool) -> Result {
        guard let targetPID else { return .notPossible }
        if let focusedAppPID {
            if focusedAppPID != targetPID {
                Log.insertion.info("AXInserter: focused app is not the target — chip, never blind paste")
                return .focusElsewhere
            }
            return .notPossible
        }
        if forcePaste { return .notPossible }
        Log.insertion.info("AXInserter: focus owner unknown — chip, never blind paste")
        return .focusUnknown
    }

    /// A SET that returned an error. A timeout (`.cannotComplete`) means the
    /// target never answered — it may still apply the insert, so pasting on
    /// top could double it. Every other error is a clean refusal.
    static func setFailedVerdict(_ error: AXError) -> Result {
        if error == .cannotComplete {
            Log.insertion.info("AXInserter: set timed out — clipboard, no second insert")
            return .unverified
        }
        return .notPossible
    }

    /// After a SET that reported success: a changed value is proof; a value we
    /// can't read is not proof of anything; an unchanged value is the Electron
    /// lie (paste is right) — unless the SET was so slow that the value may
    /// simply not have caught up yet.
    static func readBackVerdict(before: String, after: String?, setSeconds: TimeInterval) -> Result {
        guard let after else { return .unverified }
        if after != before { return .landed }
        return setSeconds >= slowSetThreshold ? .unverified : .notPossible
    }

    // MARK: - Plumbing

    private static func stringValue(of element: AXUIElement) -> String? {
        stringAttribute(kAXValueAttribute, of: element)
    }

    private static func stringAttribute(_ attribute: String, of element: AXUIElement) -> String? {
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &valueRef) == .success else {
            return nil
        }
        return valueRef as? String
    }

    private static func focusedApplicationPID(_ system: AXUIElement) -> pid_t? {
        var appRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &appRef) == .success,
              let app = appRef, CFGetTypeID(app) == AXUIElementGetTypeID() else {
            return nil
        }
        var pid: pid_t = 0
        guard AXUIElementGetPid(unsafeDowncast(app as AnyObject, to: AXUIElement.self), &pid) == .success else {
            return nil
        }
        return pid
    }

    /// XPC view services aren't always registered as running applications,
    /// so fall back to the bundle that contains the executable.
    private static func bundleIdentifier(ofPID pid: pid_t) -> String? {
        if let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier {
            return id
        }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        var url = URL(fileURLWithPath: String(cString: buffer))
        while url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
            if ["xpc", "app", "appex"].contains(url.pathExtension) {
                return Bundle(url: url)?.bundleIdentifier
            }
        }
        return nil
    }
}
