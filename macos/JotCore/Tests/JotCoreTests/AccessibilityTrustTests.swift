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

    /// The pane name and the prompt changed in the same release, so they must
    /// agree: telling a macOS 26 user to look for "Device Control and Data
    /// Access", or a 27 user to wait for a dialog that no longer exists, is the
    /// failure this pairing exists to prevent.
    func testPaneNameAndPromptAgreeOnTheRelease() {
        if AccessibilityTrust.promptAppears {
            XCTAssertEqual(AccessibilityTrust.paneName, "Accessibility",
                           "macOS 26 and earlier: the list is still called Accessibility")
        } else {
            XCTAssertEqual(AccessibilityTrust.paneName, "Device Control and Data Access",
                           "macOS 27 renamed the list and dropped the prompt together")
        }
    }

    /// The deep link has to name an anchor the privacy pane actually accepts;
    /// `Privacy_Accessibility` is this service's `revealElementKeyName` in
    /// SecurityPrivacyExtension's TCCServiceList, and opening the URL on 27.0.1
    /// lands on the renamed list.
    func testSettingsURLTargetsTheAccessibilityAnchor() {
        XCTAssertEqual(
            AccessibilityTrust.settingsURL.absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        )
    }
}
