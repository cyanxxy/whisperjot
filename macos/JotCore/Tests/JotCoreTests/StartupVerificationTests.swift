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

final class StartupVerificationTests: XCTestCase {
    // Foundation UserDefaults suite domains, checked 2026-12-26. Never
    // change the preferences of the running app or the other test suites.
    func testEveryCompleteFormattingMigrationIsIdempotent() throws {
        let suite = "migration-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let choices: [Bool?] = [nil, false, true]
        for old in choices {
            for current in choices {
                for trips in 0...4 {
                    for migrated in [false, true] {
                        defaults.removePersistentDomain(forName: suite)
                        defaults.set(old, forKey: "smartFormatting")
                        defaults.set(current, forKey: "smartTranscription")
                        defaults.set(migrated, forKey: "didMigrateSmartFormattingKeys")
                        defaults.set(Array(repeating: Date(timeIntervalSince1970: 0), count: trips), forKey: "gateTrips")
                        defaults.set(false, forKey: "SUEnableAutomaticChecks")
                        FormattingSettingsMigration.runIfNeeded(defaults: defaults)
                        let restored = !migrated && old == false && trips >= 3
                        let expected = migrated ? current : (old != false || restored)
                        XCTAssertEqual(defaults.object(forKey: "smartTranscription") as? Bool, expected)
                        XCTAssertEqual(defaults.object(forKey: "smartFormatting") as? Bool, migrated ? old : nil)
                        XCTAssertEqual(defaults.bool(forKey: "shouldAnnounceSmartRestored"), restored)
                        XCTAssertEqual(defaults.array(forKey: "gateTrips")?.count, restored ? nil : trips)
                        XCTAssertEqual(defaults.object(forKey: "SUEnableAutomaticChecks") as? Bool, false)
                        XCTAssertTrue(defaults.bool(forKey: "didMigrateSmartFormattingKeys"))
                        // Simulate the user selecting the opposite setting before relaunch.
                        defaults.set(!(expected ?? true), forKey: "smartTranscription")
                        let before = try XCTUnwrap(defaults.persistentDomain(forName: suite))
                        let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
                        FormattingSettingsMigration.runIfNeeded(defaults: reopened)
                        let after = try XCTUnwrap(reopened.persistentDomain(forName: suite))
                        XCTAssertTrue((before as NSDictionary).isEqual(to: after))
                    }
                }
            }
        }
    }

    private struct Screen: Hashable {
        let current: OnboardingStep
        let back: [OnboardingStep]
        let key: HotkeyKey
        let conflict: Bool
    }

    func testWizardGraphToFixedPoint() {
        let steps = OnboardingStep.allCases
        let keys = HotkeyKey.allCases
        var reached: Set<Screen> = []
        var queue: [Screen] = []
        func enqueue(_ state: Screen) {
            if reached.insert(state).inserted { queue.append(state) }
        }
        for key in keys {
            for conflict in [true, false] {
                for current in steps {
                    // Resume and named jumps rebuild history from the same policy.
                    let back = OnboardingPolicy.initialBackStack(
                        before: current, hotkeyKey: key, globeKeyConflicts: conflict)
                    enqueue(Screen(current: current, back: back, key: key, conflict: conflict))
                }
            }
        }
        while let state = queue.popLast() {
            let current = state.current
            let history = state.back + [current]
            let required = steps.prefix(current.index + 1).filter { $0 != .globeKey }
            guard history.filter({ $0 != .globeKey }) == required,
                  history.map(\.index) == history.map(\.index).sorted(),
                  Set(history).count == history.count else {
                return XCTFail("Unreachable or duplicate back stack \(state)")
            }
            let globe = state.key == .fn && state.conflict
            let visible = OnboardingPolicy.visibleSteps(
                current: current, hotkeyKey: state.key, globeKeyConflicts: state.conflict)
            XCTAssertEqual(visible, steps.filter { $0 != .globeKey || current == .globeKey || globe })
            let next = OnboardingPolicy.nextStep(
                after: current, hotkeyKey: state.key, globeKeyConflicts: state.conflict)
            if current == .done {
                XCTAssertEqual(next, .done)
            } else {
                guard next.index > current.index else { return XCTFail("Forward cycle at \(state)") }
                XCTAssertEqual(next == .globeKey, current == .howTo && globe)
                enqueue(Screen(current: next, back: history, key: state.key, conflict: state.conflict))
            }
            if let previous = state.back.last {
                enqueue(Screen(current: previous, back: Array(state.back.dropLast()), key: state.key, conflict: state.conflict))
            }
            for key in keys {
                enqueue(Screen(current: current, back: state.back, key: key, conflict: state.conflict))
            }
            enqueue(Screen(current: current, back: state.back, key: state.key, conflict: !state.conflict))
        }
        // Try It and Done may each have visited or skipped the Globe screen.
        XCTAssertEqual(reached.count, 80)
    }

    func testLaunchAndReadinessAgreeWithPermissions() {
        let permissions: [AccessibilityTrust.Grant] = [.none, .someApps, .allApps]
        let microphones: [OnboardingPolicy.MicrophoneAccess] = [.authorized, .notGranted, .restricted]
        for grant in permissions {
            for mic in microphones {
                for mask in 0..<16 {
                    let service = mask & 1 != 0
                    let live = mask & 2 != 0
                    let completed = mask & 4 != 0
                    let downloading = mask & 8 != 0
                    let granted = grant != .none && mic == .authorized
                    let ready = granted && live && service
                    var lookups = 0
                    func hasService() -> Bool { lookups += 1; return service }
                    let gap = SetupGap.first(accessibility: grant, engineActive: live,
                                             microphoneAuthorized: mic == .authorized, hasAPIKey: hasService())
                    let blocker = OnboardingPolicy.tryItBlocker(
                        accessibility: grant, accessibilityPaneName: "Access", dictationKeyLive: live,
                        microphoneAccess: mic, hasTranscriptionService: service,
                        downloadingModelName: downloading ? "model" : nil)
                    XCTAssertEqual(gap == nil || gap == .accessibilitySomeApps, ready)
                    XCTAssertEqual(blocker == nil, ready)
                    XCTAssertEqual(lookups, granted ? 1 : 0)
                    for step in OnboardingStep.allCases {
                        let show = OnboardingPolicy.presentsAtLaunch(
                            completed: completed, savedStep: step, hasTranscriptionKey: service,
                            microphoneAuthorized: mic == .authorized, accessibilityTrusted: grant != .none)
                        let passedPermissions = [.howTo, .globeKey, .tryIt, .done].contains(step)
                        XCTAssertEqual(show, !completed && !passedPermissions && (!granted || !service))
                    }
                }
            }
        }
    }
}
