// Copyright 2026 Mansour Damanpak
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import XCTest
@testable import JotCore

extension HotkeyVerificationTests {
    private func flags(for key: HotkeyKey) -> CGEventFlags {
        switch key {
        case .fn: return .maskSecondaryFn
        case .rightCommand: return .init(rawValue: CGEventFlags.maskCommand.rawValue | 0x10)
        case .rightOption: return .init(rawValue: CGEventFlags.maskAlternate.rawValue | 0x40)
        case .rightControl: return .init(rawValue: CGEventFlags.maskControl.rawValue | 0x2000)
        }
    }

    func testStopAtRestForgetsHeldEdgesButKeepsTheBindingAndPressCounter() {
        for key in HotkeyKey.allCases {
            for double in [false, true] {
                let engine = EventTapEngine(key: key)
                engine.setDoubleTapLockEnabled(double)
                let flags = flags(for: key)
                let before = engine.simulateStart()
                let old = engine.flagsChanged(keyCode: key.keyCode, flags: flags, at: 0, generation: before).effects
                engine.resetGrammar(press: old.press)
                engine.stop()
                // The user released the key while the tap was stopped.
                let after = engine.simulateStart()
                XCTAssertFalse(engine.flagsChanged(keyCode: key.keyCode, flags: flags, at: 1, generation: before).consume)
                let fresh = engine.flagsChanged(keyCode: key.keyCode, flags: flags, at: 1, generation: after).effects
                XCTAssertEqual(fresh.intents, [.begin], key.rawValue)
                XCTAssertGreaterThan(fresh.press, old.press)
                engine.resetGrammar(press: old.press)
                engine.updateSession(cancelPress: nil, endedPress: old.press)
                XCTAssertEqual(engine.flagsChanged(keyCode: key.keyCode, flags: [], at: 2).effects.intents, [.finalize])
                _ = engine.flagsChanged(keyCode: key.keyCode, flags: flags, at: 3)
                let tap = engine.flagsChanged(keyCode: key.keyCode, flags: [], at: 3.125).effects
                XCTAssertEqual(tap.armTimer != nil, double)
                engine.stop()
                let next = engine.simulateStart()
                let down = engine.flagsChanged(keyCode: key.keyCode, flags: flags, at: 4, generation: next).effects
                XCTAssertEqual(down.intents, [.begin])
                let up = engine.flagsChanged(keyCode: key.keyCode, flags: [], at: 4.125, generation: next).effects
                if double {
                    XCTAssertGreaterThan(up.timerID ?? 0, tap.timerID ?? 0)
                    engine.expireTimer(up, generation: after, at: 4.25)
                    let second = engine.flagsChanged(keyCode: key.keyCode, flags: flags, at: 4.3, generation: next)
                    XCTAssertEqual(second.effects.intents, [.lockIn])
                }
                engine.stop()
                let active = engine.simulateStart()
                engine.updateSession(cancelPress: -1, endedPress: nil)
                XCTAssertTrue(engine.keyDown(keyCode: 53, flags: [], isAutorepeat: false, at: 5, generation: active).consume)
                engine.stop()
                let restarted = engine.simulateStart()
                func keyDown(_ code: Int64, repeat isRepeat: Bool = false) -> HotkeyRouter.Decision {
                    engine.keyDown(keyCode: code, flags: [], isAutorepeat: isRepeat, at: 7, generation: restarted)
                }
                XCTAssertFalse(keyDown(53, repeat: true).consume)
                XCTAssertFalse(keyDown(53).consume)
                XCTAssertFalse(keyDown(49).consume)
                XCTAssertFalse(keyDown(0).consume)
                _ = engine.flagsChanged(keyCode: key.keyCode, flags: flags, at: 6, generation: restarted)
                XCTAssertEqual(keyDown(49).effects.intents, [.lockIn])
                XCTAssertEqual(keyDown(53).effects.intents, [.cancel])
                engine.stop()
            }
        }
    }

    func testTimedOutTapCannotActivateOrBlockRetry() {
        let engine = EventTapEngine()
        var monitors = [UInt64]()
        var retired: UInt64 = 0
        XCTAssertFalse(engine.start(launch: { retired = $0 }, wait: { _ in }, monitor: { monitors.append($0) }))
        XCTAssertTrue(monitors.isEmpty)
        XCTAssertFalse(engine.completeStart(generation: retired) {
            XCTFail("late tap attached its source")
            return true
        })
        XCTAssertEqual(engine.state, .stopped)
        XCTAssertTrue(engine.start(launch: { generation in
            XCTAssertNotEqual(generation, retired)
            XCTAssertTrue(engine.completeStart(generation: generation) { true })
        }, wait: { ready in
            XCTAssertEqual(ready.wait(timeout: .now()), .success)
        }, monitor: { monitors.append($0) }))
        XCTAssertTrue(engine.start(launch: { _ in XCTFail("healthy start duplicated its worker") },
                                   wait: { _ in XCTFail("healthy start waited") }, monitor: { monitors.append($0) }))
        XCTAssertEqual(monitors.count, 1)
        XCTAssertNotEqual(monitors.first, retired)
        engine.stop()
    }

    func testWorkerFailureCanRetryAndAnOldWaiterCannotClaimAReplacement() {
        let engine = EventTapEngine()
        defer { engine.stop() }
        XCTAssertFalse(engine.start(launch: { owner in
            XCTAssertFalse(engine.completeStart(generation: owner) { false })
        }, wait: { signal in
            XCTAssertEqual(signal.wait(timeout: .now()), .success)
        }, monitor: { _ in XCTFail("failed start scheduled a monitor") }))
        XCTAssertEqual(engine.state, .permissionDenied)
        var first: UInt64 = 0
        XCTAssertFalse(engine.start(launch: { first = $0 }, wait: { ready in
            engine.stop()
            let replacement = engine.simulateStart()
            XCTAssertGreaterThan(replacement, first)
            XCTAssertEqual(ready.wait(timeout: .now()), .success)
        }, monitor: { _ in XCTFail("a retired waiter installed another monitor") }))
        XCTAssertFalse(engine.completeStart(generation: first) { true })
        XCTAssertEqual(engine.state, .running)
    }

    func testStopReleasesWaitingOwnerAndLateDenialCannotOverwriteTheNextStart() {
        let engine = EventTapEngine()
        var first: UInt64 = 0
        XCTAssertFalse(engine.start(launch: { first = $0 }, wait: { ready in
            engine.stop()
            XCTAssertEqual(ready.wait(timeout: .now()), .success)
        }))
        XCTAssertTrue(engine.start(launch: { generation in
            XCTAssertTrue(engine.completeStart(generation: generation) { true })
        }, wait: { _ in }))
        XCTAssertFalse(engine.completeStart(generation: first) { false })
        XCTAssertEqual(engine.state, .running)
        engine.stop()
    }
}
