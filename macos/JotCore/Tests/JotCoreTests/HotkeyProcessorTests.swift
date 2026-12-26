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

final class HotkeyProcessorTests: XCTestCase {
    private var processor = HotkeyProcessor()

    override func setUp() {
        super.setUp()
        processor = HotkeyProcessor()
    }

    @discardableResult
    private func send(_ event: HotkeyProcessor.Event, at t: TimeInterval) -> HotkeyProcessor.Effects {
        processor.handle(event, at: t)
    }

    // MARK: Hold (push-to-talk)

    func testPendingTapRequiresAnUnexpiredUninterruptedBinding() {
        for gap in [0.499, 0.500, 0.501] {
            for toggle in [false, true] {
                var key = HotkeyProcessor()
                key.doubleTapLockEnabled = true
                _ = key.handle(.hotkeyDown, at: 0)
                _ = key.handle(.hotkeyUp, at: 0.125)
                if toggle {
                    key.doubleTapLockEnabled = false
                    key.doubleTapLockEnabled = true
                }
                let down = key.handle(.hotkeyDown, at: 0.125 + gap)
                let valid = !toggle && gap < 0.5
                XCTAssertTrue(down.disarmTimer)
                XCTAssertEqual(down.intents, valid ? [.lockIn] : [])
                XCTAssertEqual(key.handle(.hotkeyUp, at: 1.5).intents, valid ? [] : [.finalize])
            }
        }
    }

    func testHoldSpeakRelease() {
        XCTAssertEqual(send(.hotkeyDown, at: 0).intents, [.begin])
        let fx = send(.hotkeyUp, at: 2.5)
        XCTAssertEqual(fx.intents, [.finalize])
        XCTAssertFalse(processor.isSessionActive)
    }

    func testHoldExactlyAtThresholdIsHold() {
        send(.hotkeyDown, at: 0)
        XCTAssertEqual(send(.hotkeyUp, at: HotkeyTuning.holdThreshold).intents, [.finalize])
    }

    // MARK: Space-while-holding → hands-free lock (timing-free, the default gesture)

    func testSpaceWhileHoldingLocks() {
        XCTAssertEqual(send(.hotkeyDown, at: 0).intents, [.begin])
        XCTAssertEqual(send(.spaceLock, at: 0.8).intents, [.lockIn])
        XCTAssertEqual(send(.hotkeyUp, at: 1.2).intents, [], "fn release after Space-lock must not finalize")
        XCTAssertTrue(processor.isSessionActive)
        XCTAssertEqual(send(.hotkeyDown, at: 5).intents, [.finalize], "press again stops")
    }

    func testSpaceLockWorksEvenAfterLongHold() {
        send(.hotkeyDown, at: 0)
        XCTAssertEqual(send(.spaceLock, at: 4.0).intents, [.lockIn], "no timing window — any time while held")
    }

    func testSpaceInIdleAndLockedDoesNothing() {
        XCTAssertEqual(send(.spaceLock, at: 0).intents, [], "idle: space is just typing")
        send(.hotkeyDown, at: 1)
        send(.spaceLock, at: 1.5)
        XCTAssertEqual(send(.spaceLock, at: 2).intents, [], "already locked: inert")
    }

    func testEscCancelsAfterSpaceLock() {
        send(.hotkeyDown, at: 0)
        send(.spaceLock, at: 0.5)
        XCTAssertEqual(send(.escDown, at: 2).intents, [.cancel])
    }

    // MARK: Sided-modifier hotkey: a quick Space is a system chord

    func testQuickSpaceWithModifierHotkeyIsAChordNotALock() {
        processor.spaceLockMinimumHold = HotkeyTuning.modifierSpaceLockDelay
        send(.hotkeyDown, at: 0)
        XCTAssertEqual(send(.spaceLock, at: 0.1).intents, [.abortAccidental], "⌘Space = Spotlight")
        XCTAssertEqual(send(.hotkeyUp, at: 0.2).intents, [], "the chord's release is inert")
        XCTAssertFalse(processor.isSessionActive)
    }

    func testDeliberateSpaceWithModifierHotkeyLocks() {
        processor.spaceLockMinimumHold = HotkeyTuning.modifierSpaceLockDelay
        send(.hotkeyDown, at: 0)
        XCTAssertEqual(send(.spaceLock, at: HotkeyTuning.modifierSpaceLockDelay).intents, [.lockIn])
    }

    func testFnSpaceLockStaysTimingFree() {
        XCTAssertEqual(HotkeyKey.fn.spaceLockMinimumHold, 0)
        processor.spaceLockMinimumHold = HotkeyKey.fn.spaceLockMinimumHold
        send(.hotkeyDown, at: 0)
        XCTAssertEqual(send(.spaceLock, at: 0.01).intents, [.lockIn])
    }

    // MARK: Single short tap → coaching hint

    func testShortTapArmsTimerThenHints() {
        processor.doubleTapLockEnabled = true
        XCTAssertEqual(send(.hotkeyDown, at: 0).intents, [.begin])
        let up = send(.hotkeyUp, at: 0.1)
        XCTAssertEqual(up.intents, [])
        XCTAssertEqual(up.armTimer, HotkeyTuning.doubleTapWindow)
        XCTAssertTrue(processor.isSessionActive, "still recording during the double-tap window")
        XCTAssertEqual(send(.doubleTapTimeout, at: 0.7).intents, [.shortTapHint])
        XCTAssertFalse(processor.isSessionActive)
    }

    func testShortTapHintsImmediatelyByDefault() {
        // Double-tap is opt-in now (dogfood: firm taps misread as holds).
        send(.hotkeyDown, at: 0)
        let up = send(.hotkeyUp, at: 0.1)
        XCTAssertEqual(up.intents, [.shortTapHint])
        XCTAssertNil(up.armTimer)
    }

    // MARK: Double-tap → hands-free lock (opt-in)

    func testDoubleTapLocksThenPressStops() {
        processor.doubleTapLockEnabled = true
        send(.hotkeyDown, at: 0)
        send(.hotkeyUp, at: 0.1)
        let lock = send(.hotkeyDown, at: 0.3)
        XCTAssertEqual(lock.intents, [.lockIn])
        XCTAssertTrue(lock.disarmTimer)
        XCTAssertEqual(send(.hotkeyUp, at: 0.4).intents, [], "second tap's release is swallowed")
        XCTAssertTrue(processor.isSessionActive)
        // Press again = stop.
        XCTAssertEqual(send(.hotkeyDown, at: 5.0).intents, [.finalize])
        XCTAssertEqual(send(.hotkeyUp, at: 5.1).intents, [], "stop press release swallowed")
        XCTAssertFalse(processor.isSessionActive)
    }

    func testLockedIgnoresTypingAndTimeout() {
        processor.doubleTapLockEnabled = true
        send(.hotkeyDown, at: 0)
        send(.hotkeyUp, at: 0.1)
        send(.hotkeyDown, at: 0.3)
        send(.hotkeyUp, at: 0.4)
        XCTAssertEqual(send(.otherKeyDown, at: 2).intents, [], "typing while locked is allowed")
        XCTAssertEqual(send(.doubleTapTimeout, at: 3).intents, [], "stale timer ignored")
        XCTAssertTrue(processor.isSessionActive)
    }

    // MARK: Esc cancels

    func testEscWhileHolding() {
        send(.hotkeyDown, at: 0)
        XCTAssertEqual(send(.escDown, at: 1).intents, [.cancel])
        XCTAssertEqual(send(.hotkeyUp, at: 1.2).intents, [], "release after cancel is inert")
        XCTAssertFalse(processor.isSessionActive)
    }

    func testEscDuringDoubleTapWindow() {
        processor.doubleTapLockEnabled = true
        send(.hotkeyDown, at: 0)
        send(.hotkeyUp, at: 0.1)
        let fx = send(.escDown, at: 0.2)
        XCTAssertEqual(fx.intents, [.cancel])
        XCTAssertTrue(fx.disarmTimer)
    }

    func testEscWhileLocked() {
        processor.doubleTapLockEnabled = true
        send(.hotkeyDown, at: 0)
        send(.hotkeyUp, at: 0.1)
        send(.hotkeyDown, at: 0.3)
        send(.hotkeyUp, at: 0.4)
        XCTAssertEqual(send(.escDown, at: 2).intents, [.cancel])
    }

    // MARK: Accidental chord guard

    func testTypingDuringEarlyHoldAborts() {
        send(.hotkeyDown, at: 0)
        XCTAssertEqual(send(.otherKeyDown, at: 0.5).intents, [.abortAccidental])
        XCTAssertEqual(send(.hotkeyUp, at: 0.6).intents, [], "release after abort is inert")
    }

    func testTypingAfterInterruptionWindowKeepsRecording() {
        send(.hotkeyDown, at: 0)
        XCTAssertEqual(send(.otherKeyDown, at: 1.5).intents, [], "deliberate chording after 1s is fine")
        XCTAssertTrue(processor.isSessionActive)
        XCTAssertEqual(send(.hotkeyUp, at: 3).intents, [.finalize])
    }

    func testTypingDuringDoubleTapWindow() {
        processor.doubleTapLockEnabled = true
        send(.hotkeyDown, at: 0)
        send(.hotkeyUp, at: 0.1)
        let fx = send(.otherKeyDown, at: 0.2)
        XCTAssertEqual(fx.intents, [.abortAccidental], "within the 1s interruption window")
        XCTAssertTrue(fx.disarmTimer)
    }

    // MARK: Sequences & robustness

    func testNewSessionAfterHint() {
        processor.doubleTapLockEnabled = true
        send(.hotkeyDown, at: 0)
        send(.hotkeyUp, at: 0.1)
        send(.doubleTapTimeout, at: 0.6)
        XCTAssertEqual(send(.hotkeyDown, at: 1.0).intents, [.begin], "fresh session after hint")
    }

    func testSlowSecondTapStartsNewSession() {
        processor.doubleTapLockEnabled = true
        send(.hotkeyDown, at: 0)
        send(.hotkeyUp, at: 0.1)
        send(.doubleTapTimeout, at: 0.61) // window expired → hint
        let fx = send(.hotkeyDown, at: 0.8) // too late to lock
        XCTAssertEqual(fx.intents, [.begin])
    }

    func testStrayEventsInIdleAreInert() {
        XCTAssertEqual(send(.hotkeyUp, at: 0).intents, [])
        XCTAssertEqual(send(.escDown, at: 1).intents, [])
        XCTAssertEqual(send(.otherKeyDown, at: 2).intents, [])
        XCTAssertEqual(send(.doubleTapTimeout, at: 3).intents, [])
        XCTAssertFalse(processor.isSessionActive)
    }

    func testDoubleTapDisabledHintsImmediately() {
        processor.doubleTapLockEnabled = false
        send(.hotkeyDown, at: 0)
        let up = send(.hotkeyUp, at: 0.1)
        XCTAssertEqual(up.intents, [.shortTapHint], "no pending window when lock is disabled")
        XCTAssertNil(up.armTimer)
        XCTAssertFalse(processor.isSessionActive)
    }

    // MARK: Session ended elsewhere (pill stop, cap, engine death, sleep)

    func testLockReleasedWhenSessionEndsElsewhere() {
        send(.hotkeyDown, at: 0)
        send(.spaceLock, at: 0.5)
        send(.hotkeyUp, at: 0.8)
        XCTAssertEqual(processor.sessionEnded(press: processor.press).intents, [])
        XCTAssertFalse(processor.isSessionActive, "a stale lock would keep eating Esc system-wide")
        XCTAssertEqual(send(.hotkeyDown, at: 5).intents, [.begin], "next press starts, not stops")
    }

    func testLockReleasedWhileKeyStillHeldLeavesReleaseInert() {
        send(.hotkeyDown, at: 0)
        send(.spaceLock, at: 0.5)
        _ = processor.sessionEnded(press: processor.press)
        XCTAssertEqual(send(.hotkeyUp, at: 0.8).intents, [], "the Space-lock's own release")
        XCTAssertEqual(send(.hotkeyDown, at: 2).intents, [.begin])
    }

    func testPendingSecondTapReleasedAndTimerDisarmed() {
        processor.doubleTapLockEnabled = true
        send(.hotkeyDown, at: 0)
        send(.hotkeyUp, at: 0.1)
        let fx = processor.sessionEnded(press: processor.press)
        XCTAssertTrue(fx.disarmTimer)
        XCTAssertFalse(processor.isSessionActive)
        XCTAssertEqual(send(.doubleTapTimeout, at: 0.6).intents, [], "no hint for a session that's gone")
    }

    func testHeldPressGoesInertWhenItsSessionEnds() {
        send(.hotkeyDown, at: 0)
        _ = processor.sessionEnded(press: processor.press)
        XCTAssertFalse(processor.isSessionActive)
        // A Space tapped while still holding used to lock a session that no
        // longer existed, and the next press was eaten as its stop.
        XCTAssertEqual(send(.spaceLock, at: 0.5).intents, [])
        XCTAssertEqual(send(.hotkeyUp, at: 1).intents, [])
        XCTAssertEqual(send(.hotkeyDown, at: 2).intents, [.begin])
    }

    func testAResetForAnEarlierPressLeavesTheLivePressAlone() {
        send(.hotkeyDown, at: 0)
        let refused = processor.press
        send(.hotkeyUp, at: 0.1)
        send(.hotkeyDown, at: 1) // the next press, before the refusal arrives
        processor.reset(press: refused)
        XCTAssertTrue(processor.isKeyHeld)
        XCTAssertEqual(send(.hotkeyUp, at: 3).intents, [.finalize])
    }

    func testASessionEndedNoticeForAnEarlierPressLeavesTheLivePressAlone() {
        send(.hotkeyDown, at: 0)
        send(.spaceLock, at: 0.5)
        send(.hotkeyUp, at: 0.8)
        let ended = processor.press
        send(.hotkeyDown, at: 2) // stops the lock
        send(.hotkeyUp, at: 2.1)
        send(.hotkeyDown, at: 3) // a new press, before the late notice arrives
        XCTAssertEqual(processor.sessionEnded(press: ended).intents, [])
        XCTAssertTrue(processor.isKeyHeld)
        XCTAssertEqual(send(.hotkeyUp, at: 5).intents, [.finalize])
    }

    func testPressWithKeyNoLongerDownIsDropped() {
        send(.hotkeyDown, at: 0)
        _ = processor.sessionEnded(press: processor.press)
        XCTAssertFalse(processor.isSessionActive)
    }

    func testRepeatedDownWhilePressedIsIgnored() {
        send(.hotkeyDown, at: 0)
        XCTAssertEqual(send(.hotkeyDown, at: 0.1).intents, [], "duplicate down (flag glitch) ignored")
        XCTAssertEqual(send(.hotkeyUp, at: 1).intents, [.finalize])
    }

    /// Typing during the double-tap window is an accident, not a deliberate
    /// cancel — and it is ALWAYS an accident, because the window closes before
    /// the interruption window does. `(.pendingSecondTap, .otherKeyDown)`
    /// relies on that arithmetic; if the tuning changes, this fails and the
    /// branch needs its "or cancel" arm back.
    func testPendingSecondTapIsAlwaysInsideTheInterruptionWindow() {
        XCTAssertLessThan(
            HotkeyTuning.holdThreshold + HotkeyTuning.doubleTapWindow,
            HotkeyTuning.interruptionWindow,
            "a session can outlive the interruption window inside pendingSecondTap now"
        )
    }

    /// The gesture itself: a tap, then a keystroke before the second tap.
    func testTypingDuringTheDoubleTapWindowAbortsAsAccidental() {
        processor.doubleTapLockEnabled = true
        send(.hotkeyDown, at: 0)
        send(.hotkeyUp, at: 0.1) // short tap — window opens
        XCTAssertEqual(send(.otherKeyDown, at: 0.3).intents, [.abortAccidental])
        XCTAssertEqual(send(.doubleTapTimeout, at: 0.7).intents, [], "the window was disarmed")
    }
}
