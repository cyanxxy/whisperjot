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

import CoreGraphics
import XCTest
@testable import JotCore

final class HotkeyVerificationTests: XCTestCase {
    // Core Graphics keyboardEventAutorepeat (Apple, checked 2026-12-26)
    // distinguishes repeats. Derive that input from physical edges here.
    private struct Keyboard {
        var router: HotkeyRouter
        var now: TimeInterval = 0
        var held: Set<Int64> = []

        var flags: CGEventFlags {
            switch router.key {
            case .fn: return .maskSecondaryFn
            case .rightCommand: return .init(rawValue: CGEventFlags.maskCommand.rawValue | 0x10)
            case .rightOption: return .init(rawValue: CGEventFlags.maskAlternate.rawValue | 0x40)
            case .rightControl: return .init(rawValue: CGEventFlags.maskControl.rawValue | 0x2000)
            }
        }

        mutating func input(_ event: Character) -> HotkeyRouter.Decision {
            var step = HotkeyRouter.Decision.pass
            switch event {
            case "d", "u":
                let modifiers: CGEventFlags = event == "d" ? flags : []
                return router.flagsChanged(keyCode: router.key.keyCode, flags: modifiers, at: now)
            case "s", "c", "a", "e":
                let code: Int64 = event == "a" ? 0 : event == "e" ? 53 : 49
                var modifiers: CGEventFlags = router.keyIsDown ? flags : []
                if event == "c" {
                    modifiers.insert(.maskCommand)
                    modifiers.insert(CGEventFlags(rawValue: 0x08))
                }
                return router.keyDown(keyCode: code, flags: modifiers, isAutorepeat: !held.insert(code).inserted, at: now)
            case "S", "A", "E":
                let code: Int64 = event == "A" ? 0 : event == "E" ? 53 : 49
                held.remove(code)
                return router.keyUp(keyCode: code)
            case "t": router.doubleTapLockEnabled.toggle()
            case "x": router.externalPress = router.externalPress == nil ? -1 : nil
            case "z", "Z": step.effects = router.sessionEnded(press: router.processor.press - (event == "Z" ? 1 : 0))
            case "r", "R": router.resetGrammar(press: router.processor.press - (event == "R" ? 1 : 0))
            case "f": step.effects = router.setKey(router.key, at: now)
            case "g": step.effects = router.resync(keyPhysicallyDown: false, at: now)
            case "h": now += 0.5
            case "l": now += 1.25
            case "w":
                now += 0.5
                step.effects = router.doubleTapTimeout(at: now)
            default: XCTFail("Unknown input \(event)")
            }
            return step
        }

        mutating func observe(_ event: Character) -> String {
            let decision = input(event)
            let fx = decision.effects
            let intent: String = switch fx.intents.first {
            case .begin: "B"
            case .cancel: fx.press == -1 ? "X" : "C"
            case .abortAccidental: "A"
            case .shortTapHint: "T"
            case .finalize: "F"
            case .lockIn: "L"
            case nil: "-"
            }
            let consume = decision.consume ? (event == "d" || event == "u" ? "m" : "+") : "-"
            let phase: String = switch router.processor.phase {
            case .idle: "I"
            case .pressed: "D"
            case .pendingSecondTap: "P"
            case .locked: "K"
            }
            if fx.intents.count > 1 || (!fx.intents.isEmpty && intent != "X" && fx.press != router.processor.press) {
                return "wrong intent owner"
            }
            if let delay = fx.armTimer, delay != 0.5 || fx.disarmTimer { return "unexpected timer" }
            let timer = fx.armTimer != nil ? "+" : fx.disarmTimer ? "D" : "-"
            return intent + consume + timer + phase + (router.keyIsDown ? "1" : "0") + String(router.processor.press)
        }
    }

    func testEveryRouterTransition() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipIf(env["JOT_VERIFY"] != "1", "Run scripts/verify.sh for the generated key traces")
        let path = try XCTUnwrap(env["JOT_HOTKEY_CASES"])
        let rows = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
        var count = 0
        for line in rows {
            let fields = line.split(separator: " ")
            guard fields.count == 3 else { return XCTFail("Malformed trace \(line)") }
            for key in HotkeyKey.allCases where (key == .fn) == (fields[0] == "F") {
                var keyboard = Keyboard(router: HotkeyRouter(key: key))
                let actual = fields[1].map { keyboard.observe($0) }.joined()
                guard actual == fields[2] else {
                    return XCTFail("\(key) \(fields[1]) expected \(fields[2]), got \(actual)")
                }
                count += 1
            }
        }
        XCTAssertEqual(count, 40_600)
    }

    func testExpiredTimerCannotCancelAnotherWindowOnTheSamePress() {
        for key in HotkeyKey.allCases {
            for change in [false, true] {
                for next in [false, true] {
                    var keyboard = Keyboard(router: HotkeyRouter(key: key))
                    keyboard.router.doubleTapLockEnabled = true
                    XCTAssertEqual(keyboard.input("d").effects.intents, [.begin])
                    keyboard.now = 0.125
                    let first = keyboard.input("u").effects
                    if change {
                        keyboard.router.doubleTapLockEnabled = false
                        keyboard.router.doubleTapLockEnabled = true
                    }
                    keyboard.now = change ? 0.375 : 0.625
                    XCTAssertTrue(keyboard.input("d").effects.disarmTimer)
                    keyboard.now += 0.125
                    let second = keyboard.input("u").effects
                    XCTAssertEqual(first.press, second.press)
                    XCTAssertNotNil(first.armTimer)
                    XCTAssertNotNil(second.armTimer)
                    // The old timer was already dispatched when the new
                    // release armed another window on the same recording.
                    keyboard.now = 0.8125
                    XCTAssertTrue(keyboard.router.doubleTapTimeout(armedBy: first, at: keyboard.now).intents.isEmpty)
                    if next {
                        XCTAssertEqual(keyboard.input("d").effects.intents, [.lockIn])
                    } else {
                        let timeout = keyboard.router.doubleTapTimeout(armedBy: second, at: 1.25)
                        XCTAssertEqual(timeout.intents, [.shortTapHint])
                    }
                }
            }
        }
    }

    func testHoldAndChordBoundaries() {
        for key in HotkeyKey.allCases {
            for now in [0.0, 0.299, 0.300, 0.301, 0.999, 1.0, 1.001] {
                var keyboard = Keyboard(router: HotkeyRouter(key: key))
                _ = keyboard.input("d")
                keyboard.now = now
                var release = keyboard
                XCTAssertEqual(release.input("u").effects.intents, now < 0.3 ? [.shortTapHint] : [.finalize])
                var space = keyboard
                let lock = key == .fn || now >= 0.3
                let gesture = space.input("s")
                XCTAssertEqual(gesture.consume, lock)
                XCTAssertEqual(gesture.effects.intents, lock ? [.lockIn] : [.abortAccidental])
                let chord = keyboard.input("c")
                XCTAssertFalse(chord.consume)
                XCTAssertEqual(chord.effects.intents, now < 1 ? [.abortAccidental] : [])
            }
        }
    }

    func testMissingModifierReleaseKeepsOwnershipOfHeldGestures() {
        for key in HotkeyKey.allCases {
            for gesture: Character in ["s", "e"] {
                var keyboard = Keyboard(router: HotkeyRouter(key: key))
                _ = keyboard.input("d")
                keyboard.now = 1
                XCTAssertTrue(keyboard.input(gesture).consume)
                keyboard.now = 2
                _ = keyboard.input("g")
                let repeatDown = keyboard.input(gesture)
                let release = keyboard.input(gesture == "s" ? "S" : "E")
                XCTAssertTrue(repeatDown.consume && release.consume)
                XCTAssertTrue(repeatDown.effects.intents.isEmpty && release.effects.intents.isEmpty)
            }
        }
    }

    @MainActor
    func testLateTimerCannotExtendTheDoubleTapWindow() async throws {
        for key in HotkeyKey.allCases {
            let locked = try await replayTaps(from: key, to: key, enabled: true, gap: 0.625)
            XCTAssertFalse(locked, "\(key) after a 625 ms gap and both releases")
        }
    }

    @MainActor
    func testChangingBindingOrDisablingLockEndsTheOldTapWindow() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        var violations = [String]()
        for first in HotkeyKey.allCases {
            for second in HotkeyKey.allCases {
                for enabled in [true, false] {
                    let locked = try await replayTaps(from: first, to: second, enabled: enabled, gap: 0.25)
                    if locked != (first == second && enabled) {
                        violations.append("\(first) to \(second), enabled=\(enabled), locked=\(locked)")
                    }
                }
            }
        }
        XCTAssertTrue(violations.isEmpty, "\(violations.count)/32 unexpected tap outcomes: \(violations.prefix(2))")
    }

    @MainActor
    private func replayTaps(from key: HotkeyKey, to next: HotkeyKey, enabled: Bool, gap: TimeInterval) async throws -> Bool {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let previous = FileLayout.overrideRoot
        FileLayout.overrideRoot = sandbox
        defer {
            FileLayout.overrideRoot = previous
            try? FileManager.default.removeItem(at: sandbox)
        }
        var keyboard = Keyboard(router: HotkeyRouter(key: key))
        keyboard.router.doubleTapLockEnabled = true
        let capture = DictationCoordinatorTests.FakeCapture()
        let coordinator = DictationCoordinator(
            audioFactory: { capture }, transcription: ScriptedTranscription(),
            insertion: DictationCoordinatorTests.FakeInserter(), noiseHandlingEnabled: { false },
            currentProvider: { .gemini }, secureInputActive: { false }
        )
        func deliver(_ event: Character) -> HotkeyProcessor.Effects {
            let effects = keyboard.input(event).effects
            for intent in effects.intents { coordinator.handle(intent, press: effects.press) }
            return effects
        }
        _ = deliver("d")
        let deadline = Date().addingTimeInterval(2)
        while !capture.started && Date() < deadline { await Task.yield() }
        XCTAssertTrue(capture.started)
        keyboard.now = 0.125
        XCTAssertEqual(deliver("u").armTimer, 0.5)
        var disarmed = false
        if next != key || !enabled {
            let change = keyboard.router.setKey(next, at: 0.25)
            for intent in change.intents { coordinator.handle(intent, press: change.press) }
            keyboard.router.doubleTapLockEnabled = enabled
            disarmed = change.disarmTimer
        }
        keyboard.now = 0.125 + gap
        let second = deliver("d")
        if !second.disarmTimer && !disarmed { _ = deliver("w") }
        keyboard.now = 0.875 + gap
        _ = deliver("u")
        let locked = coordinator.state == .recording(locked: true)
        XCTAssertEqual(keyboard.router.processor.isSessionActive, locked)
        XCTAssertEqual(second.intents.contains(.lockIn), locked)
        coordinator.handle(.cancel)
        await coordinator.prepareForTermination()
        return locked
    }
}
