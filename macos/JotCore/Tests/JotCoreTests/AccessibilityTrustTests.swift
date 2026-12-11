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
    /// Accessibility for EVERY app on the Mac.
    func testResetIsScopedToOneApp() {
        let arguments = AccessibilityTrust.resetArguments(bundleID: "com.ammaar.jot")
        XCTAssertEqual(arguments, ["reset", "Accessibility", "com.ammaar.jot"])
    }

    /// The pane name, the prompt and the written steps change together, so
    /// they must agree: telling a macOS 26 user to look for "Device Control
    /// and Data Access", or leaving a 27 user waiting for a dialog that no
    /// longer exists with no steps on screen, is the failure this pairing
    /// exists to prevent.
    func testPaneNamePromptAndStepsAgreeOnTheRelease() {
        let steps = AccessibilityTrust.grantSteps(appName: "WhisperJot")
        if AccessibilityTrust.promptAppears {
            XCTAssertEqual(AccessibilityTrust.paneName, "Accessibility",
                           "macOS 26 and earlier: the list is still called Accessibility")
            XCTAssertNil(steps, "macOS 26's own dialog carries the steps")
        } else {
            let renamed = ["Device Control and Data Access", "System & App Protection Override"]
            XCTAssertTrue(renamed.contains(AccessibilityTrust.paneName),
                          "macOS 27 renamed the list, and 27.3 split it")
            XCTAssertEqual(steps?.contains("WhisperJot"), true,
                           "with no system dialog, the steps have to be on screen and name the app")
        }
    }

    /// The deep links use the pane id Apple documents for macOS 13 and later
    /// (ESClient.h: the older `com.apple.preference.security` "may stop
    /// working"), and each names an anchor the privacy pane accepts.
    func testSettingsURLsUseTheDocumentedPaneAndAnchors() {
        XCTAssertEqual(
            AccessibilityTrust.settingsURL.absoluteString,
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"
        )
        XCTAssertEqual(
            AccessibilityTrust.microphoneSettingsURL.absoluteString,
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Microphone"
        )
    }
}
