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

final class DictationStateMachineTests: XCTestCase {
    private func run(_ events: [DictationEvent], from start: DictationState = .idle) -> DictationState {
        events.reduce(start) { state, event in
            DictationStateMachine.transition(state, on: event) ?? state
        }
    }

    // MARK: Happy paths

    func testHoldSpeakReleaseInsert() {
        let final = run([.hotkeyBegin, .engineStarted, .finalize, .audioFinalized, .transcriptReady, .inserted])
        XCTAssertEqual(final, .done(.inserted))
    }

    func testHandsFreeLockThenStop() {
        var state = run([.hotkeyBegin, .engineStarted, .lockIn])
        XCTAssertEqual(state, .recording(locked: true))
        state = run([.finalize, .audioFinalized, .transcriptReady, .inserted], from: state)
        XCTAssertEqual(state, .done(.inserted))
    }

    // MARK: Cancellation & accidents

    func testEscCancelsWhileRecording() {
        XCTAssertEqual(run([.hotkeyBegin, .engineStarted, .cancel]), .cancelled)
    }

    func testAccidentalChordAbortsWarming() {
        XCTAssertEqual(run([.hotkeyBegin, .abortAccidental]), .cancelled)
    }

    func testEscCancelsDuringTranscription() {
        let final = run([.hotkeyBegin, .engineStarted, .finalize, .audioFinalized, .cancel])
        XCTAssertEqual(final, .cancelled)
    }

    /// Legal on purpose — the coordinator then keeps or discards on the drained
    /// engine's real duration, never on a guessed zero.
    func testEscCancelsWhileFinalizing() {
        XCTAssertEqual(run([.hotkeyBegin, .engineStarted, .finalize, .cancel]), .cancelled)
    }

    func testCannotCancelDuringInsertion() {
        let inserting = run([.hotkeyBegin, .engineStarted, .finalize, .audioFinalized, .transcriptReady])
        XCTAssertEqual(inserting, .inserting)
        XCTAssertNil(DictationStateMachine.transition(inserting, on: .cancel))
    }

    // MARK: Failure paths (never lose words)

    func testReleaseBeforeEngineStartStillFinalizes() {
        // Ultra-quick press-release: audio from t=0 must still be processed.
        XCTAssertEqual(run([.hotkeyBegin, .finalize]), .finalizing)
    }

    func testZeroBuffersIsAnErrorNeverEmptyTranscript() {
        let final = run([.hotkeyBegin, .engineStarted, .finalize, .noAudioCaptured])
        XCTAssertEqual(final, .failed(.noAudio))
    }

    func testSilenceOnlyIsCalmNotAnError() {
        let final = run([.hotkeyBegin, .engineStarted, .finalize, .silenceOnly])
        XCTAssertEqual(final, .done(.silent))
    }

    func testOfflineQueuesForRetry() {
        let final = run([.hotkeyBegin, .engineStarted, .finalize, .audioFinalized, .queuedForRetry])
        XCTAssertEqual(final, .done(.queuedForRetry))
    }

    func testMidRecordingEngineDeathPreservesAudio() {
        let final = run([.hotkeyBegin, .engineStarted, .engineFailed(.audio)])
        XCTAssertEqual(final, .finalizing, "captured audio must flow to finalize, not be dropped")
    }

    func testEngineFailureAfterAnEarlyReleaseCarriesItsReason() {
        // Key up before the start failed: "no microphone", never silence.
        let final = run([.hotkeyBegin, .finalize, .engineFailed(.noMicrophone)])
        XCTAssertEqual(final, .failed(.noMicrophone))
    }

    func testWarmingEngineFailureCarriesHonestReason() {
        let final = run([.hotkeyBegin, .engineFailed(.noMicrophone)])
        XCTAssertEqual(final, .failed(.noMicrophone))
    }

    /// The session folder could not be created: a disk problem, not a mic one (F22).
    func testSessionFolderFailureIsStorage() {
        XCTAssertEqual(run([.hotkeyBegin, .engineFailed(.storage)]), .failed(.storage))
    }

    func testTranscriptionFailureCarriesReason() {
        let final = run([.hotkeyBegin, .engineStarted, .finalize, .audioFinalized, .transcriptFailed(.auth)])
        XCTAssertEqual(final, .failed(.auth))
    }

    func testFocusChangeNeverBlindPastes() {
        let final = run([.hotkeyBegin, .engineStarted, .finalize, .audioFinalized, .transcriptReady, .frontmostChangedAwaitingChip])
        XCTAssertEqual(final, .done(.awaitingChip))
    }

    func testSecureFieldHoldsTextInHistoryOnly() {
        let final = run([.hotkeyBegin, .engineStarted, .finalize, .audioFinalized, .transcriptReady, .insertionBlockedSecure])
        XCTAssertEqual(final, .done(.heldForSecureField))
    }

    // MARK: Invalid / stale events are ignored

    func testStaleEventsReturnNil() {
        XCTAssertNil(DictationStateMachine.transition(.idle, on: .finalize))
        XCTAssertNil(DictationStateMachine.transition(.idle, on: .transcriptReady))
        XCTAssertNil(DictationStateMachine.transition(.done(.inserted), on: .inserted))
        XCTAssertNil(DictationStateMachine.transition(.cancelled, on: .transcriptReady))
        XCTAssertNil(DictationStateMachine.transition(.recording(locked: false), on: .hotkeyBegin))
    }

    func testDoubleLockIsIgnored() {
        let locked = DictationState.recording(locked: true)
        XCTAssertNil(DictationStateMachine.transition(locked, on: .lockIn))
    }

    /// Terminal means terminal for every event that belongs to the session
    /// that just ended: a late completion or a stray finalize must not revive
    /// it.
    func testTerminalStatesAreTerminal() {
        for state in [DictationState.done(.inserted), .cancelled, .failed(.network)] {
            XCTAssertTrue(state.isTerminal)
            for event in [DictationEvent.finalize, .transcriptReady, .inserted,
                          .audioFinalized, .lockIn, .cancel] {
                XCTAssertNil(DictationStateMachine.transition(state, on: event), "\(state) on \(event)")
            }
        }
    }

    /// The one exception, and the reason it is in the table: the next key press
    /// starts the next dictation from wherever the last one ended. The
    /// coordinator used to reach around the machine for this.
    func testTheNextKeyPressStartsOverFromAnyTerminalState() {
        for state in [DictationState.done(.inserted), .done(.silent), .done(.queuedForRetry),
                      .cancelled, .failed(.network), .failed(.noAudio)] {
            XCTAssertEqual(
                DictationStateMachine.transition(state, on: .hotkeyBegin), .warming,
                "a key press after \(state) is a new dictation"
            )
        }
    }

    func testAtRestMeansNoSessionIsRunning() {
        for state in [DictationState.idle, .done(.inserted), .cancelled, .failed(.network)] {
            XCTAssertTrue(state.isAtRest, "\(state)")
        }
        for state in [DictationState.warming, .recording(locked: false), .recording(locked: true),
                      .finalizing, .transcribing, .inserting] {
            XCTAssertFalse(state.isAtRest, "\(state)")
        }
    }
}
