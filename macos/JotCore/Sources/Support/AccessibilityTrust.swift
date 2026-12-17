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
import CoreGraphics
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
/// **The system prompt was gone on 27.0–27.2.** `AXIsProcessTrustedWithOptions`
/// with `kAXTrustedCheckOptionPrompt` raised no dialog there: probed
/// 2026-10-31 on 27.0.1 from an ad-hoc-signed `LSUIElement` app bundle, it
/// returned false and put no window and no process on screen, and
/// `UniversalAccessAuthWarn.app` — which used to host that dialog — is no
/// longer in `/System/Library/CoreServices`. There the pane is the only route
/// and the app may be missing from it entirely, which is what the **+** button
/// is for. 26 still prompts, and so does 27.3 when asked about every app (see
/// below). `promptAppears` is that difference, and the call stays either way:
/// it is what files the app's row.
///
/// **Scoped grants (27.3).** The list can now hold an app for only the apps
/// the user picks ("Choose Apps", the button macOS highlights), and
/// `AXIsProcessTrusted()` then "returns TRUE if the current process is trusted
/// for all applications, or if the user may have allowed it to access at least
/// one application" (AXUIElement.h, macOS 27.3 SDK, read 2026-12-17).
/// Dictation types wherever the cursor is, so only a grant for every app
/// counts as granted. `grant` tells the two apart with the SDK's new
/// `kAXTrustedCheckTargetAllApplications`; with the prompt option, the same
/// check means "the user is asked to allow it to control all applications".
///
/// **The dictation key is a second service.** The event tap is a
/// `.defaultTap` (it swallows Esc and a locking Space), which TCC gates as
/// `PostEvent`, not `Accessibility`; System Settings has only ever shown it
/// inside the same list (Apple DTS, developer forums thread 857997, read
/// 2026-12-17). The two normally move together, but a trusted process whose
/// tap still fails is possible, so whether the key runs is read from the tap,
/// never inferred from `grant`.
///
/// **Stale records.** TCC stores the grant against the app's code requirement,
/// and an ad-hoc build's requirement is its cdhash. After a rebuild the list
/// still shows the app switched ON — but the record belongs to the previous
/// binary, tccd logs "Failed to match existing code requirement", and
/// `AXIsProcessTrusted()` stays false. Toggling that row, or relaunching,
/// changes nothing: the row is not this app. Only clearing the records fixes
/// it, which is `clearStaleRecordAndRequest()`.
///
/// Which of the two a caller wants depends on what the user is most likely
/// looking at. Setup is a first run, where a reset can only take away a row the
/// user was about to switch on, so onboarding's card calls `request()`. The
/// menu's "fix setup" is reached by someone whose app has been running for a
/// while — overwhelmingly the rebuild case — so it calls
/// `clearStaleRecordAndRequest()`, which is the one thing that unsticks it.
public enum AccessibilityTrust {
    /// How much of the list's access this app holds.
    public enum Grant: Equatable, Sendable {
        case none
        /// 27.3's "Choose Apps": typing works only in the apps the user picked.
        case someApps
        case allApps
    }

    public static var grant: Grant {
        grant(anyApp: AXIsProcessTrusted(), allApps: trustedForAllApps())
    }

    /// `allApps` is nil before 27.3, where a grant always covered every app.
    static func grant(anyApp: Bool, allApps: Bool?) -> Grant {
        guard anyApp else { return .none }
        return allApps == false ? .someApps : .allApps
    }

    /// Trusted for every app: what dictation needs.
    public static var isTrusted: Bool { grant == .allApps }

    /// Whether the process may post events, the service the dictation key's
    /// tap needs (see the type's note).
    public static var canPostEvents: Bool { CGPreflightPostEventAccess() }

    /// What System Settings calls this list, for the OS the app is running on.
    /// Never hardcode either spelling: sending someone to look for a row by the
    /// wrong name is the whole failure this exists to prevent.
    ///
    /// 27.3 splits "Device Control and Data Access" in two: "System & App
    /// Protection Override" and "Accessibility", the second reserved for
    /// assistive technologies (macOS 27.3 beta 3 release notes, 192585326,
    /// and Apple's developer news of 2026-11-16, both read 2026-12-06). A
    /// key tap and a posted ⌘V are the first list's business; how `grant`
    /// reads it is in the type's note.
    public static var paneName: String {
        if #available(macOS 27.3, *) {
            return "System & App Protection Override"
        }
        if #available(macOS 27.0, *) {
            return "Device Control and Data Access"
        }
        return "Accessibility"
    }

    /// What to do when macOS asks, or in the list, where macOS no longer says
    /// so itself; nil on 26, whose own dialog carries the steps.
    public static func grantSteps(appName: String) -> String? {
        if #available(macOS 27.3, *) {
            // Apple Support 149699 (read 2026-12-17): the dialog offers Choose
            // Apps or the full override, and the list adds an app with +.
            return "Let \(appName) control every app, not Choose Apps: dictation types wherever your cursor is. If macOS doesn't ask, open \(paneName) in Privacy & Security, click +, and choose \(appName)."
        }
        if #available(macOS 27.0, *) {
            return "Switch \(appName) on in the list that opens. If it isn't listed, add it with the + button."
        }
        return nil
    }

    /// What to say when the grant covers only some apps (27.3).
    public static func allAppsSteps(appName: String) -> String {
        "\(appName) can type only into the apps you chose. Dictation types wherever your cursor is, so let it control every app in \(paneName)."
    }

    /// Whether macOS raises its own permission dialog: 26 does, 27.0–27.2 do
    /// not, and 27.3 does again when asked about every app (see the type's
    /// note). Decides whether `request()` opens the list itself.
    public static var promptAppears: Bool {
        if #available(macOS 27.3, *) { return allAppsOptions != nil }
        if #available(macOS 27.0, *) { return false }
        return true
    }

    /// Where to send the user for the grant.
    ///
    /// `com.apple.settings.PrivacySecurity.extension` is the pane id Apple
    /// gives for macOS 13 and later; the older `com.apple.preference.security`
    /// "may stop working in a future release" (EndpointSecurity/ESClient.h in
    /// the macOS 27.2 SDK, read 2026-12-06 — the one place Apple documents
    /// these links). Both landed on the same list on 27.0.1. On 27.3 the
    /// `Privacy_Accessibility` anchor names the assistive-technology list this
    /// app cannot be added to, and Apple documents no anchor for the new list
    /// (DTS: that URL "has never been documented", forums thread 857997, read
    /// 2026-12-17), so 27.3 opens Privacy & Security and the steps name the list.
    public static var settingsURL: URL {
        if #available(macOS 27.3, *) { return privacySecurityURL }
        return accessibilityListURL
    }

    static let accessibilityListURL = URL(
        string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"
    )!

    static let privacySecurityURL = URL(
        string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension"
    )!

    /// Privacy & Security › Microphone, by the same pane id.
    public static let microphoneSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Microphone"
    )!

    @MainActor
    public static func openMicrophoneSettings() {
        NSWorkspace.shared.open(microphoneSettingsURL)
    }

    @MainActor
    public static func openSettings() {
        NSWorkspace.shared.open(settingsURL)
    }

    /// Asks for the grant: raises the system prompt where there is one,
    /// files the app's row, and — only where there is no prompt — opens the
    /// list so the user can switch it on or add it with **+**. Opening it
    /// beside the prompt put two competing windows on screen; the prompt has
    /// its own way there. A no-op once trusted for every app. For a first run;
    /// the menu's fix uses `clearStaleRecordAndRequest()` (see the type's note).
    @MainActor
    public static func request() async {
        guard !isTrusted else { return }
        fileRecord()
        if !promptAppears { openSettings() }
    }

    /// `request()`, but first clears this app's own records — the one repair
    /// for a row left behind by an earlier build of the app — and always opens
    /// the list, which is what the menu item says it does. For the menu's fix
    /// and the user's explicit "it is already switched on": see the type's note.
    @MainActor
    public static func clearStaleRecordAndRequest() async {
        guard !isTrusted else { return }
        // Never without an id: a bare `tccutil reset Accessibility` clears the
        // grant of every app on the Mac.
        if let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty {
            await resetRecords(for: bundleID)
        }
        fileRecord()
        openSettings()
    }

    /// For a process whose dictation key cannot start although the list says
    /// it may: asks for the event posting the tap needs, and opens the list.
    @MainActor
    public static func requestEventAccess() {
        _ = CGRequestPostEventAccess()
        openSettings()
    }

    /// Raises the dialog where there is one (see `promptAppears`); kept on
    /// every release, because it is what adds the app to the list.
    private static func fileRecord() {
        // The literal, not `kAXTrustedCheckOptionPrompt`: that symbol imports
        // as a mutable C global, which Swift 6 rejects. Its value is
        // "AXTrustedCheckOptionPrompt" (printed from the macOS 27.0 SDK on
        // 2026-10-31; AXUIElement.h documents the key under that same name).
        var options: [String: Any] = ["AXTrustedCheckOptionPrompt": true]
        if let allAppsOptions { options[allAppsOptions.key] = allAppsOptions.value }
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    /// Nil before 27.3, where every grant covers every app.
    private static func trustedForAllApps() -> Bool? {
        guard let allAppsOptions else { return nil }
        return AXIsProcessTrustedWithOptions([allAppsOptions.key: allAppsOptions.value] as CFDictionary)
    }

    /// `kAXTrustedCheckOptionTargetBundleIdentifier` set to
    /// `kAXTrustedCheckTargetAllApplications`, both new in the macOS 27.3 SDK.
    /// Read at run time rather than linked: the header says to use the
    /// constant, not its value, and an older SDK (the CI runner's Xcode can
    /// lag) must still build. Nil on a release without them.
    private static let allAppsOptions: (key: String, value: String)? = {
        guard let key = exportedString("kAXTrustedCheckOptionTargetBundleIdentifier"),
              let value = exportedString("kAXTrustedCheckTargetAllApplications") else { return nil }
        return (key, value)
    }()

    private static func exportedString(_ symbol: String) -> String? {
        // RTLD_DEFAULT, which Swift does not import.
        guard let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), symbol) else { return nil }
        return address.assumingMemoryBound(to: CFString.self).pointee as String
    }

    /// The two services an ad-hoc rebuild leaves stale: the list's own, and
    /// the event posting the dictation key's tap needs (see the type's note).
    static let resetServices = ["Accessibility", "PostEvent"]

    /// `tccutil reset <service> <bundle id>` — scoped to this app only, and
    /// needs no administrator rights for the user's own apps.
    static func resetArguments(service: String, bundleID: String) -> [String] {
        ["reset", service, bundleID]
    }

    /// Off the main actor (tccutil is a process launch), and awaited: nothing
    /// may read the records until the stale ones are gone.
    private static func resetRecords(for bundleID: String) async {
        await Task.detached {
            for service in resetServices {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
                process.arguments = resetArguments(service: service, bundleID: bundleID)
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    process.waitUntilExit()
                    Log.permissions.info("AccessibilityTrust: cleared own \(service, privacy: .public) record (tccutil exit \(process.terminationStatus))")
                } catch {
                    // Not fatal: the list still works, and so does its + button.
                    Log.permissions.error("AccessibilityTrust: tccutil failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }.value
    }
}
