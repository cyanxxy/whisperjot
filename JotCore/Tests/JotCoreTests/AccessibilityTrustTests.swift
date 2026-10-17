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
}
