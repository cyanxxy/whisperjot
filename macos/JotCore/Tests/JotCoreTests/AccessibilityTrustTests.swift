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

import XCTest
@testable import JotCore

/// Command construction only — the suite never touches the real TCC database.
final class AccessibilityTrustTests: XCTestCase {

    /// The reset must name this app's bundle id. Without it tccutil resets
    /// the service for EVERY app on the Mac. It clears the event-posting
    /// record too: the dictation key's tap needs it, and an ad-hoc rebuild
    /// leaves it as stale as the list's own.
    func testResetIsScopedToOneAppAndCoversTheKeysService() {
        let id = "com.ammaar.jot"
        XCTAssertEqual(AccessibilityTrust.Repair.typing.commands(bundleID: id), [
            ["reset", "Accessibility", id], ["reset", "PostEvent", id],
        ])
        XCTAssertEqual(AccessibilityTrust.Repair.microphone.commands(bundleID: id), [
            ["reset", "Microphone", id],
        ])
        for repair in [AccessibilityTrust.Repair.typing, .microphone] {
            XCTAssertTrue(repair.commands(bundleID: nil).isEmpty)
            XCTAssertTrue(repair.commands(bundleID: "").isEmpty)
        }
    }

    func testRepairRechecksTheCurrentGrantAndNeverResetsLimitedOrManagedAccess() {
        for grant in [AccessibilityTrust.Grant.none, .someApps, .allApps] {
            let typing = AccessibilityTrust.Repair.typing
            let mic = AccessibilityTrust.Repair.microphone
            XCTAssertEqual(typing.available(grant: grant, microphone: .authorized), grant == .none)
            XCTAssertTrue(mic.available(grant: grant, microphone: .denied))
            XCTAssertFalse(mic.available(grant: grant, microphone: .notDetermined))
            XCTAssertFalse(mic.available(grant: grant, microphone: .restricted))
            XCTAssertFalse(mic.available(grant: grant, microphone: .authorized))
        }
        XCTAssertEqual(SetupGap.microphone.fixTitle, "Check Microphone…")
        XCTAssertEqual(SetupGap.accessibility.fixTitle, "Set Up Typing…")
        XCTAssertEqual(SetupGap.keyInactive.fixTitle, "Check Shortcut Access…")
        XCTAssertEqual(SetupGap.accessibilitySomeApps.fixTitle, "Open \(AccessibilityTrust.paneName)…")
    }

    func testDistinguishesSelectedAppsFromUnrestrictedAccess() {
        XCTAssertEqual(AccessibilityTrust.grant(anyApp: false, allApps: nil), .none)
        XCTAssertEqual(AccessibilityTrust.grant(anyApp: false, allApps: false), .none)
        XCTAssertEqual(AccessibilityTrust.grant(anyApp: true, allApps: false), .someApps)
        XCTAssertEqual(AccessibilityTrust.grant(anyApp: true, allApps: true), .allApps)
        XCTAssertEqual(AccessibilityTrust.grant(anyApp: true, allApps: nil), .allApps)
    }

    func testEverySystemGuidePairsTheRightNameWithItsInstructionsAndDestination() {
        let cases: [(AccessibilityTrust.Guide, String, Bool, Bool)] = [
            (.accessibility, "Accessibility", true, false),
            (.deviceControl, "Device Control and Data Access", false, false),
            (.protectionOverride, "System & App Protection Override", false, true),
        ]
        XCTAssertEqual(cases.count, AccessibilityTrust.Guide.allCases.count)
        for (guide, name, prompts, scoped) in cases {
            let steps = guide.steps(appName: "Example").joined(separator: " ")
            XCTAssertEqual(guide.paneName, name)
            XCTAssertTrue(steps.contains(name))
            XCTAssertTrue(steps.contains("Example"))
            XCTAssertEqual(steps.contains("Choose Apps"), scoped)
            XCTAssertEqual(guide.promptAppears, prompts)
            XCTAssertEqual(guide.choosesApps, scoped)
            XCTAssertEqual(guide.settingsURL, scoped ? AccessibilityTrust.privacySecurityURL : AccessibilityTrust.accessibilityListURL)
        }
    }

    /// The deep links use the pane id Apple documents for macOS 13 and later
    /// (ESClient.h: the older `com.apple.preference.security` "may stop
    /// working"). 27.3 has no documented anchor for its new list, and the
    /// old one names the assistive-technology list the app cannot join.
    func testSettingsURLsUseTheDocumentedPane() {
        XCTAssertEqual(
            AccessibilityTrust.accessibilityListURL.absoluteString,
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"
        )
        XCTAssertEqual(
            AccessibilityTrust.privacySecurityURL.absoluteString,
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension"
        )
        XCTAssertEqual(
            AccessibilityTrust.microphoneSettingsURL.absoluteString,
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Microphone"
        )
        let expected = AccessibilityTrust.paneName == "System & App Protection Override"
            ? AccessibilityTrust.privacySecurityURL
            : AccessibilityTrust.accessibilityListURL
        XCTAssertEqual(AccessibilityTrust.settingsURL, expected)
    }
}
