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

    func testRepeatedSlowTapStartsBackOffAndGrantChangesReopenAdmission() {
        var clock = ContinuousClock.now
        var policy = OnboardingPolicy.ShortcutBackoff()
        XCTAssertTrue(policy.permitsStart(canPost: false, now: clock))
        for delay in [5, 15, 60, 60] {
            policy.timedOut(at: clock)
            XCTAssertFalse(policy.permitsStart(canPost: false, now: clock + .seconds(2)))
            clock += .seconds(delay)
            XCTAssertFalse(policy.permitsStart(canPost: false, now: clock - .milliseconds(1)))
            XCTAssertTrue(policy.permitsStart(canPost: false, now: clock))
        }
        policy.timedOut(at: clock)
        XCTAssertTrue(policy.permitsStart(canPost: true, now: clock))
        policy.timedOut(at: clock)
        XCTAssertTrue(policy.permitsStart(canPost: true, now: clock + .seconds(5)))
    }

    func testInstalledCopyOffersWelcomeOnceEvenWithCompletedSetupAndAllGrants() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bundle = parent.appendingPathComponent("Installed.app")
        try fm.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: parent) }
        defaults.set(true, forKey: "hasCompletedOnboarding")
        defaults.set("previous choice", forKey: "transcriptionProvider")
        func launch(_ build: String) -> OnboardingStep? {
            let newCopy = OnboardingPolicy.recordInstallation(at: bundle, build: build, in: defaults)
            return OnboardingPolicy.launchStep(
                completed: defaults.bool(forKey: "hasCompletedOnboarding"),
                savedStep: .tryIt, accessibilityTrusted: true, newInstallation: newCopy
            )
        }
        XCTAssertEqual(launch("16"), .welcome, "completion from a previous installation")
        XCTAssertNil(launch("16"), "ordinary relaunch")
        try fm.moveItem(at: bundle, to: parent.appendingPathComponent("old"))
        try fm.createDirectory(at: bundle, withIntermediateDirectories: false)
        XCTAssertEqual(launch("16"), .welcome, "reinstall at the same path")
        XCTAssertNil(launch("16"))
        try fm.moveItem(at: bundle, to: parent.appendingPathComponent("replaced"))
        try fm.createDirectory(at: bundle, withIntermediateDirectories: false)
        XCTAssertNil(launch("17"), "a regular upgrade respects completed setup")
        XCTAssertNil(launch("17"))
        XCTAssertTrue(defaults.bool(forKey: "hasCompletedOnboarding"))
        XCTAssertEqual(defaults.string(forKey: "transcriptionProvider"), "previous choice")
    }

    func testExistingGrantsNeverStandInForFinishingTheWizard() {
        for step in OnboardingStep.allCases {
            XCTAssertEqual(OnboardingPolicy.launchStep(
                completed: false, savedStep: step, accessibilityTrusted: true, newInstallation: false
            ), step)
        }
    }

    func testAReinstallOffersWelcomeAfterDeferralButARelaunchRespectsIt() {
        for step in [OnboardingStep.howTo, .globeKey, .tryIt, .done] {
            XCTAssertNil(OnboardingPolicy.launchStep(
                completed: false, savedStep: step, accessibilityTrusted: false, newInstallation: false))
            XCTAssertEqual(OnboardingPolicy.launchStep(
                completed: false, savedStep: step, accessibilityTrusted: false, newInstallation: true), .welcome)
        }
    }

    func testMissingBundleDoesNotLoseFirstLaunchOrResetCompletedSetup() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertFalse(OnboardingPolicy.recordInstallation(at: url, build: "16", in: defaults))
        XCTAssertEqual(OnboardingPolicy.launchStep(
            completed: false, savedStep: .welcome, accessibilityTrusted: false, newInstallation: false), .welcome)
        XCTAssertNil(OnboardingPolicy.launchStep(
            completed: true, savedStep: .welcome, accessibilityTrusted: false, newInstallation: false))
    }

    func testRepairReturnsDirectlyToPracticeOrReview() {
        for origin in [OnboardingStep.tryIt, .done] {
            for target in [OnboardingStep.apiKey, .microphone, .accessibility] {
                for cancel in [false, true] {
                    var path = OnboardingPolicy.Navigation(start: origin, key: .fn, conflict: true)
                    let original = path
                    path.repair(target)
                    XCTAssertEqual(path.current, target)
                    XCTAssertEqual(path.furthest, origin)
                    OnboardingPolicy.saveStep(path.resumeStep, in: defaults)
                    XCTAssertEqual(OnboardingPolicy.savedStep(in: defaults), origin)
                    if cancel { path.back() }
                    else { path.advance(from: target, key: .fn, conflict: true) }
                    XCTAssertEqual(path, original)
                    path.advance(from: target, key: .fn, conflict: true)
                    XCTAssertEqual(path, original, "a late callback must not advance twice")
                    path.back()
                    XCTAssertEqual(path.current, origin == .done ? .tryIt : .globeKey)
                }
            }
        }
    }

    func testRailJumpEndsRepairAndRebuildsTheActualBackStack() {
        var path = OnboardingPolicy.Navigation(start: .done, key: .fn, conflict: true)
        path.repair(.accessibility)
        path.jump(to: .tryIt, key: .rightOption, conflict: true)
        path.back()
        XCTAssertEqual(path.current, .howTo)
        path.advance(from: .howTo, key: .rightOption, conflict: true)
        XCTAssertEqual(path.current, .tryIt)
        path.jump(to: .welcome, key: .fn, conflict: false)
        XCTAssertEqual(path.furthest, .done)
        XCTAssertFalse(path.canGoBack)
        path.advance(from: .welcome, key: .fn, conflict: false)
        path.advance(from: .welcome, key: .fn, conflict: false)
        XCTAssertEqual(path.current, .apiKey)
        path.back()
        XCTAssertEqual(path.current, .welcome)
    }

    func testOnlyWordsDeliveredToThePracticeBoxCount() {
        func matches(_ target: String?, _ transcript: String?, _ field: String) -> Bool {
            OnboardingPolicy.practiceMatches(target: target, appID: "test.setup", transcript: transcript, field: field)
        }
        XCTAssertFalse(matches(nil, "one", "one"))
        XCTAssertFalse(matches("test.other", "one", "one"))
        XCTAssertFalse(matches("test.setup", nil, "one"))
        XCTAssertFalse(matches("test.setup", " ", "one"))
        XCTAssertFalse(matches("test.setup", "one", "two"))
        XCTAssertTrue(matches("test.setup", " one ", "example: one"))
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

    func testOnboardingDistinguishesTheDefaultFromAChosenProvider() {
        var reads = 0
        func hasKey() -> Bool { reads += 1; return true }
        for provider in SettingsStore.TranscriptionProvider.allCases {
            XCTAssertEqual(SettingsStore.onboardingProvider(stored: provider.rawValue, hasLegacyKey: hasKey()), provider)
        }
        XCTAssertNil(SettingsStore.onboardingProvider(stored: "future", hasLegacyKey: hasKey()))
        XCTAssertEqual(reads, 0)
        XCTAssertNil(SettingsStore.onboardingProvider(stored: nil, hasLegacyKey: false))
        XCTAssertEqual(SettingsStore.onboardingProvider(stored: nil, hasLegacyKey: hasKey()), .gemini)
        XCTAssertEqual(reads, 1)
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
        XCTAssertTrue(denied?.contains("Allow microphone access") == true)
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
        XCTAssertTrue(unconfigured?.contains("Choose a transcription service") == true)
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
        XCTAssertTrue(blocker?.contains("Enable typing") == true)
    }

    func testScopedAccessAllowsTryItAndDoesNotMaskMissingMic() {
        for mic in [OnboardingPolicy.MicrophoneAccess.authorized, .notGranted, .restricted] {
            let blocker = OnboardingPolicy.tryItBlocker(
                accessibility: .someApps, accessibilityPaneName: "System & App Protection Override",
                dictationKeyLive: true, microphoneAccess: mic, hasTranscriptionService: true
            )
            XCTAssertEqual(blocker == nil, mic == .authorized)
        }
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
        XCTAssertTrue(blocker?.contains("dictation key hasn’t started") == true)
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

    @MainActor
    func testTryItRecognizesThisAttemptAfterTheSavedReceiptDropsFractionalSeconds() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let entered = Date(timeIntervalSince1970: 10.25)
        var meta = SessionMeta(id: UUID(), startedAt: entered.addingTimeInterval(0.5), status: .inserted)
        meta.cleanedTranscript = "Hello."
        meta.targetAppBundleID = "test.setup"
        XCTAssertTrue(meta.write(to: folder))
        let receipt = try XCTUnwrap(SessionMeta.read(from: folder))
        XCTAssertLessThan(receipt.startedAt, entered, "control for a lossy saved timestamp")
        let attempt = PracticeAttempt(appID: "test.setup") { _ in DictationRecord(meta: receipt, folder: folder) }
        attempt.started(id: meta.id, target: meta.targetAppBundleID)
        attempt.reset()
        XCTAssertNil(attempt.update(field: "Hello."), "a start before entry cannot qualify")
        attempt.started(id: meta.id, target: meta.targetAppBundleID)
        XCTAssertEqual(attempt.update(field: "Hello."), .landed(heard: nil, written: "Hello.", isPartial: false))
    }

    func testTryItOutcomeIgnoresEmptyCleanedTranscript() {
        XCTAssertEqual(
            OnboardingPolicy.tryItOutcome(rawTranscript: "hi", cleanedTranscript: "   "),
            .none
        )
    }

    func testTryItOutcomeRevealsWhenRawDiffersFromClean() {
        let outcome = OnboardingPolicy.tryItOutcome(
            rawTranscript: "um let's meet at 1pm actually no 2pm",
            cleanedTranscript: "Let's meet at 2pm."
        )
        XCTAssertEqual(outcome, .reveal(raw: "um let's meet at 1pm actually no 2pm", clean: "Let's meet at 2pm."))
    }

    /// "You said" must be what the user said. With no raw transcript there is
    /// nothing to show there, however close the text is to the script.
    func testTryItOutcomeNeverInventsWhatWasSaid() {
        let outcome = OnboardingPolicy.tryItOutcome(
            rawTranscript: nil,
            cleanedTranscript: "Let's schedule the meeting for 2pm."
        )
        XCTAssertEqual(outcome, .celebrated)
    }

    func testTryItOutcomeCelebratesPlainDictation() {
        let outcome = OnboardingPolicy.tryItOutcome(
            rawTranscript: "Testing one two three.",
            cleanedTranscript: "Testing one two three."
        )
        XCTAssertEqual(outcome, .celebrated)
    }
}
