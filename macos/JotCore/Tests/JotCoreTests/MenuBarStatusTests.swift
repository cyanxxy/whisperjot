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

final class MenuBarStatusTests: XCTestCase {
    private func derive(
        _ state: DictationState, gap: SetupGap? = nil, keyProblem: DictationFailure? = nil
    ) -> MenuBarStatus {
        MenuBarStatus.derive(state: state, gap: gap, keyProblem: keyProblem, keyName: "fn")
    }

    // MARK: - The launch race

    func testIdleReplayDoesNotWipeAttentionWhileSetupIsIncomplete() {
        // The coordinator's $state replays .idle a tick after launch; with a gap
        // open, that must still read as attention.
        let status = derive(.idle, gap: .accessibility)
        XCTAssertEqual(status.icon, .attention)
        XCTAssertEqual(status.line, SetupGap.accessibility.message)
        XCTAssertEqual(status.gap, .accessibility)
    }

    func testIdleWithNothingMissingIsReady() {
        let status = derive(.idle)
        XCTAssertEqual(status.icon, .idle)
        XCTAssertEqual(status.line, "Ready — hold fn to dictate")
        XCTAssertNil(status.gap)
        XCTAssertFalse(status.canStop)
    }

    // MARK: - Live session state

    func testSessionStatesDriveTheLine() {
        XCTAssertEqual(derive(.warming).line, "Listening…")
        XCTAssertEqual(derive(.recording(locked: false)).line, "Listening…")
        XCTAssertEqual(derive(.recording(locked: true)).line, "Hands-free — tap fn to stop")
        for state in [DictationState.finalizing, .transcribing, .inserting] {
            XCTAssertEqual(derive(state).line, "Transcribing…")
            XCTAssertEqual(derive(state).icon, .processing)
        }
    }

    func testOnlyCapturingStatesCanBeStopped() {
        XCTAssertTrue(derive(.warming).canStop)
        XCTAssertTrue(derive(.recording(locked: false)).canStop)
        XCTAssertTrue(derive(.recording(locked: true)).canStop)
        for state in [DictationState.idle, .finalizing, .transcribing, .inserting,
                      .done(.inserted), .cancelled, .failed(.network)] {
            XCTAssertFalse(derive(state).canStop, "\(state)")
        }
    }

    func testAnActiveSessionShowsItsStateEvenWithAGap() {
        // No key yet still records (it fails at the API and lands in History) —
        // the menu should say what is happening now, not what is missing.
        let status = derive(.recording(locked: false), gap: .apiKey)
        XCTAssertEqual(status.icon, .listening)
        XCTAssertEqual(status.line, "Listening…")
        XCTAssertEqual(status.gap, .apiKey, "the fix item stays available")
    }

    // MARK: - Key problems outlive the toast

    func testAuthFailureKeepsAttentionAfterTheSessionEnds() {
        XCTAssertEqual(derive(.failed(.auth), keyProblem: .auth).icon, .attention)
        XCTAssertEqual(derive(.idle, keyProblem: .auth).icon, .attention)
        XCTAssertEqual(derive(.idle, keyProblem: .modelAccess).icon, .attention)
    }

    /// A 403/404 from the interactions endpoint is as often the endpoint or
    /// the model name as the key — the line must not blame the key.
    func testModelAccessPointsAtAdvancedNotTheKey() {
        let line = derive(.idle, keyProblem: .modelAccess).line
        XCTAssertEqual(line, MenuBarStatus.modelRefusedLine)
        XCTAssertTrue(line.contains("Settings → Advanced"))
        XCTAssertFalse(line.localizedCaseInsensitiveContains("key"))
    }

    func testOtherFailuresRestToReady() {
        XCTAssertEqual(derive(.failed(.network)).icon, .idle)
        XCTAssertEqual(derive(.done(.silent)).icon, .idle)
    }

    func testSetupGapOutranksAKeyProblem() {
        XCTAssertEqual(derive(.idle, gap: .apiKey, keyProblem: .auth).line, SetupGap.apiKey.message)
    }

    // MARK: - Which gap comes first

    func testGapOrder() {
        XCTAssertEqual(SetupGap.first(accessibility: .none, engineActive: false,
                                      microphoneAuthorized: false, hasAPIKey: false), .accessibility)
        XCTAssertEqual(SetupGap.first(accessibility: .allApps, engineActive: true,
                                      microphoneAuthorized: false, hasAPIKey: false), .microphone)
        XCTAssertEqual(SetupGap.first(accessibility: .allApps, engineActive: true,
                                      microphoneAuthorized: true, hasAPIKey: false), .apiKey)
        XCTAssertEqual(SetupGap.first(accessibility: .allApps, engineActive: false,
                                      microphoneAuthorized: true, hasAPIKey: true), .keyInactive)
        XCTAssertNil(SetupGap.first(accessibility: .allApps, engineActive: true,
                                    microphoneAuthorized: true, hasAPIKey: true))
    }

    func testScopedGrantIsInformationalAndNeverMasksSetup() {
        let scoped = SetupGap.first(accessibility: .someApps, engineActive: true,
                                    microphoneAuthorized: true, hasAPIKey: true)
        XCTAssertEqual(scoped, .accessibilitySomeApps)
        XCTAssertEqual(derive(.idle, gap: scoped).icon, .idle)
        XCTAssertEqual(SetupGap.first(accessibility: .someApps, engineActive: true,
                                      microphoneAuthorized: false, hasAPIKey: true), .microphone)
        XCTAssertEqual(SetupGap.first(accessibility: .someApps, engineActive: false,
                                      microphoneAuthorized: true, hasAPIKey: true), .keyInactive)
    }

    func testScopedGrantKeepsItsActionButCannotHideTheFailedService() {
        for problem in [DictationFailure.auth, .modelAccess] {
            let status = derive(.idle, gap: .accessibilitySomeApps, keyProblem: problem)
            XCTAssertEqual(status.icon, .attention)
            XCTAssertEqual(status.line, derive(.idle, keyProblem: problem).line)
            XCTAssertEqual(status.gap, .accessibilitySomeApps)
        }
    }

    func testKeychainIsNotReadWhileAPermissionIsMissing() {
        var reads = 0
        func hasKey() -> Bool { reads += 1; return true }
        _ = SetupGap.first(accessibility: .none, engineActive: false,
                           microphoneAuthorized: true, hasAPIKey: hasKey())
        _ = SetupGap.first(accessibility: .allApps, engineActive: true,
                           microphoneAuthorized: false, hasAPIKey: hasKey())
        XCTAssertEqual(reads, 0)
    }

    func testOnlyTheKeyArrivesWithoutPolling() {
        XCTAssertFalse(SetupGap.apiKey.isPermission)
        XCTAssertTrue(SetupGap.accessibility.isPermission)
        XCTAssertTrue(SetupGap.keyInactive.isPermission)
        XCTAssertTrue(SetupGap.microphone.isPermission)
    }
}
