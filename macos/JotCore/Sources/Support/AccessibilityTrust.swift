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
import Foundation

/// Accessibility trust, and the two repairs of it macOS leaves to the app.
///
/// The TCC service is still `kTCCServiceAccessibility`, but its list in System
/// Settings was renamed in macOS 27: **Accessibility** on 26 and earlier,
/// **Device Control and Data Access** from 27 on — verified 2026-10-31 on
/// 27.0.1 in SecurityPrivacyExtension's own `Localizable.loctable`
/// (`ACCESSIBILITY` → "Device Control and Data Access"; `LISTEN_EVENT` →
/// "Input Monitoring", so the two lists are *not* merged). The app supports
/// both releases, so no user-facing string may hardcode either name: they all
/// come from `paneName`.
///
/// **The system prompt is gone on 27.** `AXIsProcessTrustedWithOptions` with
/// `kAXTrustedCheckOptionPrompt` no longer raises a dialog there: probed
/// 2026-10-31 on 27.0.1 from an ad-hoc-signed `LSUIElement` app bundle, it
/// returned false and put no window and no process on screen, and
/// `UniversalAccessAuthWarn.app` — which used to host that dialog — is no
/// longer in `/System/Library/CoreServices`. On 27 the pane is the only route
/// and the app may be missing from it entirely, which is what the **+** button
/// is for; on 26 the prompt still appears. `promptAppears` is that difference,
/// and the call stays either way: it is what files the app's row.
///
/// **Stale records.** TCC stores the grant against the app's code requirement,
/// and an ad-hoc build's requirement is its cdhash. After a rebuild the list
/// still shows the app switched ON — but the record belongs to the previous
/// binary, tccd logs "Failed to match existing code requirement", and
/// `AXIsProcessTrusted()` stays false. Toggling that row, or relaunching,
/// changes nothing: the row is not this app. Only clearing the record fixes it,
/// which is `clearStaleRecordAndRequest()`.
///
/// Which of the two a caller wants depends on what the user is most likely
/// looking at. Setup is a first run, where a reset can only take away a row the
/// user was about to switch on, so onboarding's card calls `request()`. The
/// menu's "fix setup" is reached by someone whose app has been running for a
/// while — overwhelmingly the rebuild case — so it calls
/// `clearStaleRecordAndRequest()`, which is the one thing that unsticks it.
public enum AccessibilityTrust {
    public static var isTrusted: Bool { AXIsProcessTrusted() }

    /// What System Settings calls this list, for the OS the app is running on.
    /// Never hardcode either spelling: sending someone to look for a row by the
    /// wrong name is the whole failure this exists to prevent.
    ///
    /// 27.3 splits "Device Control and Data Access" in two: "System & App
    /// Protection Override" and "Accessibility", the second reserved for
    /// assistive technologies (macOS 27.3 beta 3 release notes, 192585326,
    /// and Apple's developer news of 2026-11-16, both read 2026-12-06). A
    /// key tap and a posted ⌘V are the first list's business. Apple has not
    /// yet documented which API answers for which list, so this is the name
    /// only; `isTrusted` is unchanged and needs retesting on 27.3.
    public static var paneName: String {
        if #available(macOS 27.3, *) {
            return "System & App Protection Override"
        }
        if #available(macOS 27.0, *) {
            return "Device Control and Data Access"
        }
        return "Accessibility"
    }

    /// What to do in the list once it is open, where macOS no longer says so
    /// itself; nil on 26, whose own dialog carries the steps.
    public static func grantSteps(appName: String) -> String? {
        if #available(macOS 27.3, *) {
            // Apple Support 149699 (read 2026-12-06): +, then the app, then
            // the full override rather than a list of chosen apps.
            return "In the list that opens, click +, choose \(appName), and pick the option that covers every app, not Choose Apps: dictation types wherever your cursor is."
        }
        if #available(macOS 27.0, *) {
            return "Switch \(appName) on in the list that opens. If it isn't listed, add it with the + button."
        }
        return nil
    }

    /// Whether macOS still raises its own permission dialog (26 does, 27 does
    /// not — see the type's note). Drives whether the UI has to explain the
    /// **+** button.
    public static var promptAppears: Bool {
        if #available(macOS 27.0, *) { return false }
        return true
    }

    /// The list in System Settings › Privacy & Security.
    ///
    /// `com.apple.settings.PrivacySecurity.extension` is the pane id Apple
    /// gives for macOS 13 and later; the older `com.apple.preference.security`
    /// "may stop working in a future release" (EndpointSecurity/ESClient.h in
    /// the macOS 27.2 SDK, read 2026-12-06 — the one place Apple documents
    /// these links). Both landed on the same list on 27.0.1.
    public static let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"
    )!

    /// Privacy & Security › Microphone, by the same pane id.
    public static let microphoneSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Microphone"
    )!

    @MainActor
    public static func openMicrophoneSettings() {
        NSWorkspace.shared.open(microphoneSettingsURL)
    }

    /// Asks for the grant: raises the system prompt where there still is one,
    /// files the app's row, and opens the list so the user can switch it on —
    /// or add it with **+**. A no-op once trusted. For a first run; the menu's
    /// fix uses `clearStaleRecordAndRequest()` instead (see the type's note).
    @MainActor
    public static func request() async {
        guard !isTrusted else { return }
        fileRecord()
        NSWorkspace.shared.open(settingsURL)
    }

    /// `request()`, but first clears this app's own record — the one repair for
    /// a row left behind by an earlier build of the app. For the menu's fix and
    /// the user's explicit "it is already switched on": see the type's note.
    @MainActor
    public static func clearStaleRecordAndRequest() async {
        guard !isTrusted else { return }
        // Never without an id: a bare `tccutil reset Accessibility` clears the
        // grant of every app on the Mac.
        if let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty {
            await resetRecord(for: bundleID)
        }
        fileRecord()
        NSWorkspace.shared.open(settingsURL)
    }

    /// Raises the dialog on macOS 26 and none on 27 (see the type's note);
    /// kept for both, because it is what adds the app to the list.
    private static func fileRecord() {
        // The literal, not `kAXTrustedCheckOptionPrompt`: that symbol imports
        // as a mutable C global, which Swift 6 rejects. Its value is
        // "AXTrustedCheckOptionPrompt" (printed from the macOS 27.0 SDK on
        // 2026-10-31; AXUIElement.h documents the key under that same name).
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    /// `tccutil reset Accessibility <bundle id>` — scoped to this app only, and
    /// needs no administrator rights for the user's own apps.
    static func resetArguments(bundleID: String) -> [String] {
        ["reset", "Accessibility", bundleID]
    }

    /// Off the main actor (tccutil is a process launch), and awaited: nothing
    /// may read the record until the stale one is gone.
    private static func resetRecord(for bundleID: String) async {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            process.arguments = resetArguments(bundleID: bundleID)
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                process.waitUntilExit()
                Log.permissions.info("AccessibilityTrust: cleared own record (tccutil exit \(process.terminationStatus))")
            } catch {
                // Not fatal: the list still works, and so does its + button.
                Log.permissions.error("AccessibilityTrust: tccutil failed: \(error.localizedDescription, privacy: .public)")
            }
        }.value
    }
}
