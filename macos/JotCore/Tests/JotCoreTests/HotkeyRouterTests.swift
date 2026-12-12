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

import CoreGraphics
import XCTest
@testable import JotCore

/// The tap's consume/pass-through rules, driven with synthetic keycodes and
/// flags — no CGEventTap, no Accessibility trust.
final class HotkeyRouterTests: XCTestCase {
    private var router = HotkeyRouter()

    private let space: Int64 = 49
    private let esc: Int64 = 53
    private let letterA: Int64 = 0

    override func setUp() {
        super.setUp()
        router = HotkeyRouter(key: .fn)
    }

    // MARK: Helpers

    @discardableResult
    private func fn(_ down: Bool, at t: TimeInterval) -> HotkeyRouter.Decision {
        router.flagsChanged(keyCode: 63, flags: down ? .maskSecondaryFn : [], at: t)
    }

    @discardableResult
    private func keyDown(
        _ code: Int64, flags: CGEventFlags = [], repeat isRepeat: Bool = false, at t: TimeInterval
    ) -> HotkeyRouter.Decision {
        router.keyDown(keyCode: code, flags: flags, isAutorepeat: isRepeat, at: t)
    }

    // MARK: Baseline

    func testHotkeyFlagsAreConsumedAndOtherModifiersPass() {
        let down = fn(true, at: 0)
        XCTAssertTrue(down.consume)
        XCTAssertEqual(down.effects.intents, [.begin])
        let shift = router.flagsChanged(keyCode: 56, flags: [.maskShift, .maskSecondaryFn], at: 0.1)
        XCTAssertFalse(shift.consume, "another modifier is not ours")
        XCTAssertEqual(fn(false, at: 1).effects.intents, [.finalize])
    }

    func testDuplicateFlagEdgePassesThrough() {
        fn(true, at: 0)
        let again = fn(true, at: 0.1)
        XCTAssertFalse(again.consume)
        XCTAssertEqual(again.effects.intents, [])
    }

    func testTypingOutsideSessionPassesUntouched() {
        let d = keyDown(letterA, at: 0)
        XCTAssertFalse(d.consume)
        XCTAssertEqual(d.effects.intents, [])
        XCTAssertFalse(keyDown(esc, at: 1).consume, "Esc is only ours while dictating")
        XCTAssertFalse(keyDown(space, at: 2).consume)
    }

    func testSpaceWhileHoldingFnLocksAndIsConsumed() {
        fn(true, at: 0)
        let d = keyDown(space, at: 0.05)
        XCTAssertTrue(d.consume)
        XCTAssertEqual(d.effects.intents, [.lockIn], "fn has no system Space chord — timing-free")
    }

    // MARK: ⌘Space / ⌃Space / ⌥Space with a sided-modifier hotkey

    /// Device-dependent bits as the HID system sets them for each sided key.
    private let rightCmd = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x10)
    private let leftCmd = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x08)
    private let rightCtl = CGEventFlags(rawValue: CGEventFlags.maskControl.rawValue | 0x2000)

    func testQuickCommandSpacePassesThroughToSpotlight() {
        router = HotkeyRouter(key: .rightCommand)
        XCTAssertEqual(router.flagsChanged(keyCode: 54, flags: rightCmd, at: 0).effects.intents, [.begin])
        let d = keyDown(space, flags: rightCmd, at: 0.08)
        XCTAssertFalse(d.consume, "⌘Space belongs to Spotlight")
        XCTAssertEqual(d.effects.intents, [.abortAccidental], "the young session was a chord")
    }

    func testHeldRightCommandThenSpaceLocks() {
        router = HotkeyRouter(key: .rightCommand)
        _ = router.flagsChanged(keyCode: 54, flags: rightCmd, at: 0)
        let d = keyDown(space, flags: rightCmd, at: 0.6)
        XCTAssertTrue(d.consume)
        XCTAssertEqual(d.effects.intents, [.lockIn])
    }

    func testQuickControlSpacePassesThroughForRightControl() {
        router = HotkeyRouter(key: .rightControl)
        _ = router.flagsChanged(keyCode: 62, flags: rightCtl, at: 0)
        XCTAssertFalse(keyDown(space, flags: rightCtl, at: 0.1).consume, "⌃Space switches input source")
    }

    func testSpaceWithAnotherModifierIsNeverTheLock() {
        // fn held, then ⌃⌘Space (emoji picker) — a chord, however long fn was held.
        fn(true, at: 0)
        let d = keyDown(space, flags: [.maskSecondaryFn, .maskCommand, .maskControl], at: 3)
        XCTAssertFalse(d.consume)
        XCTAssertNotEqual(d.effects.intents, [.lockIn])
        // Right ⌘ held with Left ⌘ too: the other side counts as another modifier.
        router = HotkeyRouter(key: .rightCommand)
        _ = router.flagsChanged(keyCode: 54, flags: rightCmd, at: 0)
        let both = CGEventFlags(rawValue: rightCmd.rawValue | leftCmd.rawValue)
        XCTAssertFalse(keyDown(space, flags: both, at: 3).consume)
    }

    func testOwnModifierFamilyIsNotAnotherModifier() {
        XCTAssertFalse(HotkeyKey.rightCommand.hasOtherModifiers(in: rightCmd))
        XCTAssertTrue(HotkeyKey.rightCommand.hasOtherModifiers(in: leftCmd))
        XCTAssertFalse(HotkeyKey.rightControl.hasOtherModifiers(in: rightCtl))
        XCTAssertTrue(HotkeyKey.rightOption.hasOtherModifiers(in: rightCmd))
        XCTAssertTrue(HotkeyKey.fn.hasOtherModifiers(in: rightCmd))
        XCTAssertFalse(HotkeyKey.fn.hasOtherModifiers(in: [.maskSecondaryFn, .maskShift]), "Shift isn't a chord")
    }

    // MARK: Tap revival — the key-up may have happened while the tap was off

    func testRevivalSynthesizesMissedRelease() {
        fn(true, at: 0)
        // ...tap disabled; user releases fn; the event is lost...
        XCTAssertEqual(router.resync(keyPhysicallyDown: false, at: 3).intents, [.finalize])
        XCTAssertFalse(router.keyIsDown)
        XCTAssertFalse(router.processor.isSessionActive, "recording must not run forever")
        XCTAssertFalse(keyDown(space, at: 4).consume, "Space types again")
        XCTAssertEqual(fn(true, at: 5).effects.intents, [.begin], "next press is a press, not a duplicate edge")
    }

    func testRevivalWithKeyStillHeldChangesNothing() {
        fn(true, at: 0)
        XCTAssertEqual(router.resync(keyPhysicallyDown: true, at: 3).intents, [])
        XCTAssertTrue(router.processor.isKeyHeld)
        XCTAssertEqual(fn(false, at: 4).effects.intents, [.finalize])
    }

    func testRevivalNeverSynthesizesAPress() {
        XCTAssertEqual(router.resync(keyPhysicallyDown: true, at: 1).intents, [])
        XCTAssertFalse(router.processor.isSessionActive)
    }

    func testRevivalAfterSpaceLockReleasesEdgeButKeepsLock() {
        fn(true, at: 0)
        keyDown(space, at: 0.5)
        XCTAssertEqual(router.resync(keyPhysicallyDown: false, at: 3).intents, [])
        XCTAssertTrue(router.processor.isSessionActive, "still hands-free")
        XCTAssertEqual(fn(true, at: 5).effects.intents, [.finalize], "next press stops it")
    }

    // MARK: Autorepeat and key-up of a swallowed press

    func testEscAutorepeatAndReleaseStayOurs() {
        fn(true, at: 0)
        XCTAssertTrue(keyDown(esc, at: 0.5).consume)
        XCTAssertTrue(keyDown(esc, repeat: true, at: 1.0).consume, "vim must not see the echo")
        XCTAssertTrue(keyDown(esc, repeat: true, at: 1.05).consume)
        XCTAssertTrue(router.keyUp(keyCode: esc).consume, "nor the release of a press it never saw")
        XCTAssertFalse(router.keyUp(keyCode: esc).consume, "one release per swallowed press")
        XCTAssertFalse(keyDown(esc, at: 2).consume, "after the cancel, Esc is the app's again")
        XCTAssertFalse(router.keyUp(keyCode: esc).consume)
    }

    func testLockingSpaceAutorepeatDoesNotType() {
        fn(true, at: 0)
        XCTAssertTrue(keyDown(space, at: 0.5).consume)
        let echo = keyDown(space, repeat: true, at: 1.0)
        XCTAssertTrue(echo.consume)
        XCTAssertEqual(echo.effects.intents, [], "echoes never re-fire the gesture")
        XCTAssertTrue(router.keyUp(keyCode: space).consume)
    }

    func testExternalEscAutorepeatIsSwallowed() {
        router.externalSessionActive = true
        XCTAssertTrue(keyDown(esc, at: 0).consume)
        XCTAssertTrue(keyDown(esc, repeat: true, at: 0.5).consume)
        XCTAssertTrue(router.keyUp(keyCode: esc).consume)
    }

    func testUnswallowedKeysRepeatAndReleaseUntouched() {
        // A key held from before the session: its echoes neither abort nor get eaten.
        fn(true, at: 0)
        let echo = keyDown(letterA, repeat: true, at: 0.2)
        XCTAssertFalse(echo.consume)
        XCTAssertEqual(echo.effects.intents, [], "a held key must not abort the session")
        XCTAssertFalse(router.keyUp(keyCode: letterA).consume)
        XCTAssertFalse(keyDown(space, flags: .maskCommand, at: 0.4).consume, "a chord Space passes…")
        XCTAssertFalse(keyDown(space, repeat: true, at: 0.9).consume, "…and so do its echoes")
        XCTAssertFalse(router.keyUp(keyCode: space).consume)
    }

    func testStaleSwallowedEntryClearsOnNextFreshPress() {
        fn(true, at: 0)
        keyDown(esc, at: 0.5) // its key-up is lost (tap off)
        XCTAssertFalse(keyDown(esc, at: 3).consume, "no session: a fresh Esc is the app's")
        XCTAssertFalse(router.keyUp(keyCode: esc).consume, "and so is its release")
    }

    // MARK: Changing the dictation key mid-hold

    func testRekeyMidHoldEndsThePressAndKeepsTheWords() {
        fn(true, at: 0)
        let fx = router.setKey(.rightOption, at: 2)
        XCTAssertEqual(fx.intents, [.finalize], "the old key's up will never match again")
        XCTAssertFalse(router.processor.isSessionActive)
        XCTAssertFalse(fn(false, at: 2.5).consume, "fn is no longer ours")
        let rightOpt = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x40)
        XCTAssertEqual(router.flagsChanged(keyCode: 61, flags: rightOpt, at: 3).effects.intents, [.begin])
    }

    func testRekeyAppliesTheNewKeysSpaceRule() {
        router = HotkeyRouter(key: .fn)
        _ = router.setKey(.rightCommand, at: 0)
        XCTAssertEqual(router.processor.spaceLockMinimumHold, HotkeyTuning.modifierSpaceLockDelay)
    }

    func testSameKeyReapplyMidHoldChangesNothing() {
        fn(true, at: 0)
        XCTAssertEqual(router.setKey(.fn, at: 1).intents, [])
        XCTAssertTrue(router.processor.isKeyHeld)
        XCTAssertEqual(fn(false, at: 2).effects.intents, [.finalize])
    }

    func testEscDuringSessionIsConsumedAndCancels() {
        fn(true, at: 0)
        let d = keyDown(esc, at: 0.5)
        XCTAssertTrue(d.consume)
        XCTAssertEqual(d.effects.intents, [.cancel])
    }

    func testEscDuringExternalSessionCancels() {
        router.externalSessionActive = true
        let d = keyDown(esc, at: 0)
        XCTAssertTrue(d.consume)
        XCTAssertEqual(d.effects.intents, [.cancel])
    }

    func testTypingDuringSessionPassesAndClassifies() {
        fn(true, at: 0)
        let d = keyDown(letterA, at: 0.2)
        XCTAssertFalse(d.consume, "typing is never swallowed")
        XCTAssertEqual(d.effects.intents, [.abortAccidental])
    }
}
