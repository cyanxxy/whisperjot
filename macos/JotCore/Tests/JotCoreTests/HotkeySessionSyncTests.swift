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

/// The seam between the hotkey grammar and the session coordinator, driven the
/// way DictationController drives it: router intents into the real coordinator,
/// refused begins and state changes fed back through `HotkeySessionSync`.
@MainActor
final class HotkeySessionSyncTests: XCTestCase {
    func testRestingDotRequiresAnActiveShortcutAndOptIn() {
        for active in [false, true] {
            for enabled in [false, true] {
                XCTAssertEqual(HotkeySessionSync.showsIdleDot(shortcutActive: active, enabled: enabled), active && enabled)
            }
        }
    }

    private typealias Fakes = DictationCoordinatorTests
    private var router = HotkeyRouter(key: .fn)
    private var coordinator: DictationCoordinator!
    private var capture: Fakes.FakeCapture!
    private var sandbox: URL!

    // The async overrides, not the ObjC `setUp()`: this class is `@MainActor`,
    // so its properties are too, and only the async form inherits that
    // isolation instead of running nonisolated.
    override func setUp() async throws {
        try await super.setUp()
        sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("gt-tests-\(UUID().uuidString)", isDirectory: true)
        FileLayout.overrideRoot = sandbox
        router = HotkeyRouter(key: .fn)
        let capture = Fakes.FakeCapture()
        self.capture = capture
        coordinator = DictationCoordinator(
            audioFactory: { capture },
            transcription: Fakes.FakeTranscription(delayNanos: 5_000_000_000),
            insertion: Fakes.FakeInserter(),
            noiseHandlingEnabled: { false },
            secureInputActive: { false }
        )
    }

    override func tearDown() async throws {
        FileLayout.overrideRoot = nil
        if let sandbox { try? FileManager.default.removeItem(at: sandbox) }
        try await super.tearDown()
    }

    private func pump() async {
        for _ in 0..<8 { await Task.yield() }
    }

    /// DictationController's intent loop, verbatim in shape.
    private func deliver(_ decision: HotkeyRouter.Decision) {
        for intent in decision.effects.intents {
            let accepted = coordinator.handle(intent, press: decision.effects.press)
            if !accepted, intent == .begin {
                router.resetGrammar(press: decision.effects.press)
            }
        }
    }

    private func fn(_ down: Bool, at t: TimeInterval) {
        deliver(router.flagsChanged(keyCode: 63, flags: down ? .maskSecondaryFn : [], at: t))
    }

    private func startHandsFreeFromUI() async {
        coordinator.handle(.begin)
        coordinator.handle(.lockIn)
        await pump()
        XCTAssertEqual(coordinator.state, .recording(locked: true))
    }

    // MARK: Bug: fn could not stop a UI-started hands-free session

    func testFnTapStopsUIStartedHandsFree() async {
        await startHandsFreeFromUI()
        fn(true, at: 10)
        fn(false, at: 10.1)
        XCTAssertEqual(coordinator.state, .finalizing, "a tap of the dictation key is the stop gesture")
        XCTAssertFalse(router.processor.isSessionActive)
    }

    func testFnHoldStopsUIStartedHandsFree() async {
        await startHandsFreeFromUI()
        fn(true, at: 10)
        fn(false, at: 11)
        XCTAssertEqual(coordinator.state, .finalizing)
        XCTAssertFalse(router.processor.isSessionActive)
    }

    // MARK: Bug: fn could not stop a UI-started hands-free session still warming

    /// The pill dot / menu item, with the engine not up yet: `.warming`, the
    /// lock-in latched. A slow (Bluetooth) mic holds it there long enough for
    /// the user to press fn to stop — and the refused begin reset the grammar.
    private func startHandsFreeFromUIStillWarming() {
        coordinator.handle(.begin)
        coordinator.handle(.lockIn)
        XCTAssertEqual(coordinator.state, .warming)
        XCTAssertTrue(coordinator.isHandsFreePending)
    }

    func testFnTapStopsUIStartedHandsFreeWhileWarming() async {
        startHandsFreeFromUIStillWarming()
        fn(true, at: 10)
        XCTAssertTrue(router.processor.isSessionActive, "the press is the stop gesture — keep it")
        fn(false, at: 10.1)
        XCTAssertEqual(coordinator.state, .finalizing, "a tap stops it, it doesn't coach-and-cancel")
        XCTAssertFalse(router.processor.isSessionActive)
        await pump()
        XCTAssertFalse(capture.started, "the deferred engine start must not resurrect the mic")
    }

    func testFnHoldStopsUIStartedHandsFreeWhileWarming() async {
        startHandsFreeFromUIStillWarming()
        fn(true, at: 10)
        fn(false, at: 11)
        XCTAssertEqual(coordinator.state, .finalizing)
        XCTAssertFalse(router.processor.isSessionActive)
    }

    /// Only the hands-free case keeps the press: a hold-to-talk session still
    /// warming is the grammar's own, and a second press there is a phantom.
    func testRefusedBeginWhileWarmingKeepsThePressOnlyForHandsFree() {
        XCTAssertFalse(HotkeySessionSync.shouldResetGrammar(afterRefusedBeginIn: .warming, handsFreePending: true))
        XCTAssertTrue(HotkeySessionSync.shouldResetGrammar(afterRefusedBeginIn: .warming, handsFreePending: false))
        XCTAssertTrue(
            HotkeySessionSync.shouldResetGrammar(afterRefusedBeginIn: .finalizing, handsFreePending: true),
            "the flag only speaks for .warming"
        )
    }

    /// Esc during that warming: the grammar is idle, so the external route
    /// must carry it, or the user cannot cancel a session they can see.
    func testEscCancelsUIStartedHandsFreeWhileWarming() {
        startHandsFreeFromUIStillWarming()
        router.externalPress = -1 // what DictationController sets for .warming
        deliver(router.keyDown(keyCode: 53, flags: [], isAutorepeat: false, at: 10))
        XCTAssertEqual(coordinator.state, .cancelled)
    }

    // MARK: Bug: grammar stayed .locked after the coordinator ended the session

    func testPillStopReleasesSpaceLockedGrammar() async {
        fn(true, at: 0)
        await pump()
        deliver(router.keyDown(keyCode: 49, flags: .maskSecondaryFn, isAutorepeat: false, at: 0.5))
        fn(false, at: 0.8)
        await pump()
        XCTAssertEqual(coordinator.state, .recording(locked: true))
        XCTAssertTrue(router.processor.isSessionActive)

        // Pill stop button → .finalize straight into the coordinator.
        let before = coordinator.state
        coordinator.handle(.finalize)
        if HotkeySessionSync.shouldEndGrammarSession(from: before, to: coordinator.state, live: coordinator.state) {
            _ = router.sessionEnded(press: router.processor.press)
        }
        XCTAssertFalse(router.processor.isSessionActive)
        XCTAssertFalse(
            router.keyDown(keyCode: 53, flags: [], isAutorepeat: false, at: 3).consume,
            "Esc belongs to the user's app again"
        )
    }

    func testCaptureEndDetection() {
        let end = HotkeySessionSync.shouldEndGrammarSession
        XCTAssertTrue(end(.recording(locked: true), .finalizing, .finalizing))
        XCTAssertTrue(end(.recording(locked: false), .failed(.audio), .idle))
        XCTAssertTrue(end(.warming, .failed(.noMicrophone), .failed(.noMicrophone)))
        XCTAssertTrue(end(.recording(locked: true), .cancelled, .idle))
        XCTAssertFalse(end(.transcribing, .done(.inserted), .done(.inserted)), "never touched the grammar")
        XCTAssertFalse(end(.warming, .recording(locked: false), .recording(locked: false)))
        XCTAssertFalse(
            end(.recording(locked: true), .finalizing, .warming),
            "late notice for the old session must not tear down the new one"
        )
    }

    func testRefusedBeginWhileBusyStillResetsGrammar() async {
        // The phantom-lock guard: a press refused because a session is in flight
        // must not leave the grammar armed (a Space-lock on it would strand .locked).
        XCTAssertTrue(HotkeySessionSync.shouldResetGrammar(afterRefusedBeginIn: .finalizing))
        XCTAssertTrue(HotkeySessionSync.shouldResetGrammar(afterRefusedBeginIn: .transcribing))
        XCTAssertTrue(HotkeySessionSync.shouldResetGrammar(afterRefusedBeginIn: .inserting))
        XCTAssertTrue(HotkeySessionSync.shouldResetGrammar(afterRefusedBeginIn: .idle), "secure-input refusal")
        XCTAssertTrue(HotkeySessionSync.shouldResetGrammar(afterRefusedBeginIn: .recording(locked: false)))
        XCTAssertFalse(HotkeySessionSync.shouldResetGrammar(afterRefusedBeginIn: .recording(locked: true)))
    }
}
