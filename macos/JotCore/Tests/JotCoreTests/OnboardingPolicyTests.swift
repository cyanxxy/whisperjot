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
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "OnboardingPolicyTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    /// The regression: a grant lost to a rebuild or an update must not bring
    /// the wizard back once setup was finished.
    func testAFinishedSetupNeverReopensTheWizardWhateverIsMissing() {
        XCTAssertFalse(OnboardingPolicy.presentsAtLaunch(
            completed: true, savedStep: .welcome, hasTranscriptionKey: false, microphoneAuthorized: false, accessibilityTrusted: false))
    }

    func testAnUnfinishedSetupReopensWhileAnythingIsMissing() {
        XCTAssertTrue(OnboardingPolicy.presentsAtLaunch(
            completed: false, savedStep: .accessibility, hasTranscriptionKey: true, microphoneAuthorized: true, accessibilityTrusted: false))
        XCTAssertFalse(OnboardingPolicy.presentsAtLaunch(
            completed: false, savedStep: .accessibility, hasTranscriptionKey: true, microphoneAuthorized: true, accessibilityTrusted: true))
    }

    /// "Set up later" on Accessibility moves on rather than finishing, so a
    /// window closed after it must not bring the wizard back at every launch.
    func testClosingAfterSkippingAccessibilityDoesNotReopenAtLaunch() {
        for step in [OnboardingStep.howTo, .globeKey, .tryIt, .done] {
            XCTAssertFalse(OnboardingPolicy.presentsAtLaunch(
                completed: false, savedStep: step, hasTranscriptionKey: true,
                microphoneAuthorized: true, accessibilityTrusted: false), "\(step)")
        }
    }

    // MARK: - Step order & navigation

    /// Accessibility always advances to How To (the dictation-key picker) so
    /// skipping Accessibility ("Set up later") still reaches the key picker,
    /// Try It, and Done (login items).
    func testAccessibilityAdvancesToHowToAndReachesDone() {
        let afterAccessibility = OnboardingPolicy.nextStep(
            after: .accessibility, hotkeyKey: .rightOption, globeKeyConflicts: true)
        XCTAssertEqual(afterAccessibility, .howTo)

        let afterHowTo = OnboardingPolicy.nextStep(
            after: afterAccessibility, hotkeyKey: .rightOption, globeKeyConflicts: true)
        XCTAssertEqual(afterHowTo, .tryIt)

        let afterTryIt = OnboardingPolicy.nextStep(
            after: afterHowTo, hotkeyKey: .rightOption, globeKeyConflicts: true)
        XCTAssertEqual(afterTryIt, .done)

        // Advancing at the end stays at `.done`.
        XCTAssertEqual(
            OnboardingPolicy.nextStep(after: .done, hotkeyKey: .fn, globeKeyConflicts: true),
            .done
        )
    }

    /// Picking `fn` on How To visits the Globe-key step when Globe conflicts,
    /// and skips it when another key is picked or Globe is already Do Nothing.
    func testPickingFnOnHowToRoutesToGlobeKeyOnlyWhenConflicting() {
        XCTAssertEqual(
            OnboardingPolicy.nextStep(after: .howTo, hotkeyKey: .fn, globeKeyConflicts: true),
            .globeKey
        )
        XCTAssertEqual(
            OnboardingPolicy.nextStep(after: .globeKey, hotkeyKey: .fn, globeKeyConflicts: true),
            .tryIt
        )
        XCTAssertEqual(
            OnboardingPolicy.nextStep(after: .howTo, hotkeyKey: .fn, globeKeyConflicts: false),
            .tryIt
        )
        XCTAssertEqual(
            OnboardingPolicy.nextStep(after: .howTo, hotkeyKey: .rightOption, globeKeyConflicts: true),
            .tryIt
        )
    }

    /// Reopening setup mid-way seeds the Back stack with every prior step so
    /// the user is never stranded without a way back to service or mic setup.
    func testInitialBackStackPopulatesPriorStepsOnResume() {
        XCTAssertEqual(
            OnboardingPolicy.initialBackStack(before: .welcome, hotkeyKey: .fn, globeKeyConflicts: true),
            []
        )
        XCTAssertEqual(
            OnboardingPolicy.initialBackStack(before: .accessibility, hotkeyKey: .fn, globeKeyConflicts: true),
            [.welcome, .apiKey, .microphone]
        )
        XCTAssertEqual(
            OnboardingPolicy.initialBackStack(before: .howTo, hotkeyKey: .fn, globeKeyConflicts: true),
            [.welcome, .apiKey, .microphone, .accessibility]
        )
        XCTAssertEqual(
            OnboardingPolicy.initialBackStack(before: .tryIt, hotkeyKey: .fn, globeKeyConflicts: true),
            [.welcome, .apiKey, .microphone, .accessibility, .howTo, .globeKey]
        )
        XCTAssertEqual(
            OnboardingPolicy.initialBackStack(before: .tryIt, hotkeyKey: .rightOption, globeKeyConflicts: true),
            [.welcome, .apiKey, .microphone, .accessibility, .howTo]
        )
        XCTAssertEqual(
            OnboardingPolicy.initialBackStack(before: .done, hotkeyKey: .fn, globeKeyConflicts: false),
            [.welcome, .apiKey, .microphone, .accessibility, .howTo, .tryIt]
        )
        // Even if the user resolved the Globe conflict outside the app before
        // reopening on `.globeKey`, Back still leads cleanly to `.howTo`.
        XCTAssertEqual(
            OnboardingPolicy.initialBackStack(before: .globeKey, hotkeyKey: .fn, globeKeyConflicts: false),
            [.welcome, .apiKey, .microphone, .accessibility, .howTo]
        )
    }

    // MARK: - Saved step persistence & legacy migration

    func testSavedStepRoundTripAndForget() {
        XCTAssertEqual(OnboardingPolicy.savedStep(in: defaults), .welcome)

        OnboardingPolicy.saveStep(.howTo, in: defaults)
        XCTAssertEqual(OnboardingPolicy.savedStep(in: defaults), .howTo)

        OnboardingPolicy.forgetSavedStep(in: defaults)
        XCTAssertEqual(OnboardingPolicy.savedStep(in: defaults), .welcome)
    }

    func testLegacyIntegerSavedStepsMapToOriginalScreens() {
        // Before the reorder, 4 was `globeKey` and 5 was `howTo`.
        defaults.set(4, forKey: OnboardingPolicy.savedStepKey)
        XCTAssertEqual(OnboardingPolicy.savedStep(in: defaults), .globeKey)

        defaults.set(5, forKey: OnboardingPolicy.savedStepKey)
        XCTAssertEqual(OnboardingPolicy.savedStep(in: defaults), .howTo)

        // Out-of-bounds or unrecognized values fall back safely to `.welcome`.
        defaults.set(99, forKey: OnboardingPolicy.savedStepKey)
        XCTAssertEqual(OnboardingPolicy.savedStep(in: defaults), .welcome)

        defaults.set("nonexistent", forKey: OnboardingPolicy.savedStepKey)
        XCTAssertEqual(OnboardingPolicy.savedStep(in: defaults), .welcome)
    }

    func testStepAtIndex() {
        XCTAssertEqual(OnboardingStep.at(index: 0), .welcome)
        XCTAssertEqual(OnboardingStep.at(index: 4), .howTo)
        XCTAssertEqual(OnboardingStep.at(index: 5), .globeKey)
        XCTAssertNil(OnboardingStep.at(index: -1))
        XCTAssertNil(OnboardingStep.at(index: OnboardingStep.allCases.count))
    }

    // MARK: - Try It blockers

    func testTryItBlockerReturnsNilWhenEverythingIsReady() {
        XCTAssertNil(OnboardingPolicy.tryItBlocker(
            accessibility: .allApps,
            accessibilityPaneName: "Accessibility",
            dictationKeyLive: true,
            microphoneAccess: .authorized,
            hasTranscriptionService: true
        ))
    }

    func testTryItBlockerDistinguishesRestrictedFromNotGrantedMicrophone() {
        let restricted = OnboardingPolicy.tryItBlocker(
            accessibility: .allApps,
            accessibilityPaneName: "Accessibility",
            dictationKeyLive: true,
            microphoneAccess: .restricted,
            hasTranscriptionService: true
        )
        XCTAssertNotNil(restricted)
        XCTAssertTrue(restricted?.contains("managed setting") == true)
        XCTAssertFalse(restricted?.contains("Go back to the mic step") == true)

        let denied = OnboardingPolicy.tryItBlocker(
            accessibility: .allApps,
            accessibilityPaneName: "Accessibility",
            dictationKeyLive: true,
            microphoneAccess: .notGranted,
            hasTranscriptionService: true
        )
        XCTAssertTrue(denied?.contains("Go back to the mic step") == true)
    }

    func testTryItBlockerReportsActiveDownloadInsteadOfMissingService() {
        let downloading = OnboardingPolicy.tryItBlocker(
            accessibility: .allApps,
            accessibilityPaneName: "Accessibility",
            dictationKeyLive: true,
            microphoneAccess: .authorized,
            hasTranscriptionService: false,
            downloadingModelName: "Parakeet v3"
        )
        XCTAssertTrue(downloading?.contains("Still downloading Parakeet v3") == true)

        let unconfigured = OnboardingPolicy.tryItBlocker(
            accessibility: .allApps,
            accessibilityPaneName: "Accessibility",
            dictationKeyLive: true,
            microphoneAccess: .authorized,
            hasTranscriptionService: false
        )
        XCTAssertTrue(unconfigured?.contains("No transcription service is ready yet") == true)
    }

    func testTryItBlockerNamesAccessibilityPaneFirst() {
        let blocker = OnboardingPolicy.tryItBlocker(
            accessibility: .none,
            accessibilityPaneName: "Device Control and Data Access",
            dictationKeyLive: false,
            microphoneAccess: .notGranted,
            hasTranscriptionService: false
        )
        XCTAssertTrue(blocker?.contains("Device Control and Data Access") == true)
        XCTAssertTrue(blocker?.contains("menu bar") == true)
    }

    /// A 27.3 "Choose Apps" grant passes `AXIsProcessTrusted()`, and Try It
    /// types into this app's own window, so without this the test dictation
    /// succeeds while every other app refuses the text.
    func testTryItBlockerCatchesAGrantForSomeApps() {
        let blocker = OnboardingPolicy.tryItBlocker(
            accessibility: .someApps,
            accessibilityPaneName: "System & App Protection Override",
            dictationKeyLive: true,
            microphoneAccess: .authorized,
            hasTranscriptionService: true
        )
        XCTAssertTrue(blocker?.contains("only in the apps you chose") == true)
        XCTAssertTrue(blocker?.contains("System & App Protection Override") == true)
    }

    /// Granted, but the tap did not start: the key is dead, and the screen
    /// must say so rather than invite a dictation that cannot begin.
    func testTryItBlockerReportsADeadKeyDespiteTheGrant() {
        let blocker = OnboardingPolicy.tryItBlocker(
            accessibility: .allApps,
            accessibilityPaneName: "Accessibility",
            dictationKeyLive: false,
            microphoneAccess: .authorized,
            hasTranscriptionService: true
        )
        XCTAssertTrue(blocker?.contains("dictation key hasn't started") == true)
    }

    // MARK: - Progress dots & deep links

    func testProgressDotsSkipTheGlobeKeyScreenWhenItDoesNotApply() {
        let skipped = OnboardingPolicy.visibleSteps(current: .howTo, hotkeyKey: .fn, globeKeyConflicts: false)
        XCTAssertFalse(skipped.contains(.globeKey))
        XCTAssertEqual(skipped.count, OnboardingStep.allCases.count - 1)

        let needed = OnboardingPolicy.visibleSteps(current: .howTo, hotkeyKey: .fn, globeKeyConflicts: true)
        XCTAssertEqual(needed, OnboardingStep.allCases)
    }

    /// Fixing the conflict on the Globe key screen clears the condition, but
    /// the screen is still showing and its dot must stay.
    func testProgressDotsKeepTheGlobeKeyScreenWhileItIsShowing() {
        let steps = OnboardingPolicy.visibleSteps(current: .globeKey, hotkeyKey: .fn, globeKeyConflicts: false)
        XCTAssertTrue(steps.contains(.globeKey))
    }

    func testDeepLinksNameAStepOrAPosition() {
        XCTAssertEqual(OnboardingStep(deepLink: "tryIt"), .tryIt)
        XCTAssertEqual(OnboardingStep(deepLink: "4"), .howTo)
        XCTAssertNil(OnboardingStep(deepLink: "nope"))
        XCTAssertNil(OnboardingStep(deepLink: "42"))
    }

    // MARK: - Try It celebration & reveal

    func testTryItOutcomeIgnoresRecordsFromBeforeScreenAppeared() {
        let appeared = Date(timeIntervalSince1970: 1_000)
        let outcome = OnboardingPolicy.tryItOutcome(
            rawTranscript: "um hello",
            cleanedTranscript: "Hello.",
            startedAt: appeared.addingTimeInterval(-1),
            appearedAt: appeared
        )
        XCTAssertEqual(outcome, .none)
    }

    func testTryItOutcomeIgnoresEmptyCleanedTranscript() {
        let now = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(
            OnboardingPolicy.tryItOutcome(rawTranscript: "hi", cleanedTranscript: "   ", startedAt: now, appearedAt: now),
            .none
        )
    }

    func testTryItOutcomeRevealsWhenRawDiffersFromClean() {
        let now = Date(timeIntervalSince1970: 1_000)
        let outcome = OnboardingPolicy.tryItOutcome(
            rawTranscript: "um let's meet at 1pm actually no 2pm",
            cleanedTranscript: "Let's meet at 2pm.",
            startedAt: now,
            appearedAt: now
        )
        XCTAssertEqual(outcome, .reveal(raw: "um let's meet at 1pm actually no 2pm", clean: "Let's meet at 2pm."))
    }

    /// "You said" must be what the user said. With no raw transcript there is
    /// nothing to show there, however close the text is to the script.
    func testTryItOutcomeNeverInventsWhatWasSaid() {
        let now = Date(timeIntervalSince1970: 1_000)
        let outcome = OnboardingPolicy.tryItOutcome(
            rawTranscript: nil,
            cleanedTranscript: "Let's schedule the meeting for 2pm.",
            startedAt: now,
            appearedAt: now
        )
        XCTAssertEqual(outcome, .celebrated)
    }

    func testTryItOutcomeCelebratesPlainDictation() {
        let now = Date(timeIntervalSince1970: 1_000)
        let outcome = OnboardingPolicy.tryItOutcome(
            rawTranscript: "Testing one two three.",
            cleanedTranscript: "Testing one two three.",
            startedAt: now,
            appearedAt: now
        )
        XCTAssertEqual(outcome, .celebrated)
    }
}
