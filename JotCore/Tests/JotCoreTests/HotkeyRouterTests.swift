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
