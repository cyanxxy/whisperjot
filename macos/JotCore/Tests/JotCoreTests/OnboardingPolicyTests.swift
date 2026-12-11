// Copyright 2026 Mansour Damanpak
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

final class OnboardingPolicyTests: XCTestCase {
    /// The regression: a grant lost to a rebuild or an update must not bring
    /// the wizard back once setup was finished.
    func testAFinishedSetupNeverReopensTheWizardWhateverIsMissing() {
        XCTAssertFalse(OnboardingPolicy.presentsAtLaunch(
            completed: true, hasTranscriptionKey: false, microphoneAuthorized: false, accessibilityTrusted: false))
    }

    func testAnUnfinishedSetupReopensWhileAnythingIsMissing() {
        XCTAssertTrue(OnboardingPolicy.presentsAtLaunch(
            completed: false, hasTranscriptionKey: true, microphoneAuthorized: true, accessibilityTrusted: false))
        XCTAssertFalse(OnboardingPolicy.presentsAtLaunch(
            completed: false, hasTranscriptionKey: true, microphoneAuthorized: true, accessibilityTrusted: true))
    }
}
