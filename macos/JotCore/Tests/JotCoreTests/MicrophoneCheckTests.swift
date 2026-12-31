// Copyright 2026 Mansour Damanpak
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import XCTest
@testable import JotCore

@MainActor
final class MicrophoneCheckTests: XCTestCase {
    private let headphones = AudioInputDevices.Device(id: 89, name: "Headphones")
    private let builtIn = AudioInputDevices.Device(id: 78, name: "Built-in")
    private var current: AudioDeviceID? = 89
    private var selection: [AudioDeviceID] = []
    private var delays: [Duration] = []
    private var activity: [Bool] = []
    private var available = true

    private func makeCheck(
        graph: @escaping @Sendable () -> any CaptureGraph,
        set: ((AudioDeviceID) -> Bool)? = nil,
        pause: ((Duration) async throws -> Void)? = nil
    ) -> MicrophoneCheck {
        MicrophoneCheck(
            makeGraph: graph, devices: { [self] in [headphones, builtIn] },
            current: { [self] in current },
            select: { [self] id in
                selection.append(id)
                if let set { return set(id) }
                current = id
                return true
            },
            canStart: { [self] in available },
            onActivity: { [self] active in activity.append(active) },
            pause: { [self] delay in
                delays.append(delay)
                try await pause?(delay)
            }
        )
    }

    private func waitUntil(_ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !done() {
            if ContinuousClock.now >= deadline { throw MeterTimeout() }
            await Task.yield()
        }
    }

    private struct MeterTimeout: Error {}

    private func stop(_ check: MicrophoneCheck) async throws {
        check.stop()
        try await waitUntil { !check.isActive }
        XCTAssertEqual(check.phase, .idle)
        XCTAssertEqual(check.level, 0)
    }

    func testMeterRetainsOwnershipUntilCloseAndAcrossAnExplicitRestart() async throws {
        for replace in [false, true] {
            activity = []
            let meter = ClosingMeter()
            defer { meter.allowClose.signal() }
            let next = ScriptedMicrophone(.speaking([]))
            let check = makeCheck(graph: {
                if meter.source.didStart { return next }
                return meter
            })
            check.start()
            try await waitUntil { meter.closing.wait(timeout: .now()) == .success }
            XCTAssertEqual(check.phase, .heard)
            XCTAssertTrue(meter.isRunning)
            XCTAssertTrue(check.isActive)
            if replace { check.start() }
            meter.allowClose.signal()
            try await waitUntil { replace ? next.didStart : !check.isActive }
            XCTAssertFalse(meter.isRunning)
            if replace {
                XCTAssertEqual(activity, [true], "a stale close must not prewarm over a new graph")
                XCTAssertTrue(check.isActive)
                XCTAssertTrue(next.isRunning)
            }
            try await stop(check)
            XCTAssertEqual(activity, [true, false])
            XCTAssertFalse(next.isRunning)
        }
    }

    func testHearingReleasesTheMeterAndADeviceChangeDoesNotRestartIt() async throws {
        let graph = ScriptedMicrophone(.speaking([Int16](repeating: 600, count: 7 * 1600)))
        let check = makeCheck(graph: { graph })
        check.start()
        try await waitUntil { check.phase == .heard && !graph.isRunning && check.openedInput == nil }
        XCTAssertFalse(check.isActive)
        XCTAssertEqual(activity, [true, false])
        let settled = check.generation
        current = builtIn.id
        check.refreshInputs()
        XCTAssertEqual(check.generation, settled)
        XCTAssertEqual(check.selectedInput, builtIn.id)
        XCTAssertEqual(check.phase, .heard)
        XCTAssertFalse(check.isActive)
        try await stop(check)
        XCTAssertEqual(activity, [true, false])
    }

    func testBusyDictationDoesNotEvenBrieflyClaimTheMeter() async {
        available = false
        let graph = ScriptedMicrophone(.speaking([]))
        let check = makeCheck(graph: { graph })
        check.start()
        XCTAssertFalse(check.isActive)
        XCTAssertTrue(activity.isEmpty)
        guard case .failed = check.phase else { return XCTFail("show a busy explanation immediately") }
        XCTAssertFalse(graph.didStart)
    }

    func testBluetoothSwitchStopsFirstAndRetriesZeroChannelFormat() async throws {
        let previous = ScriptedMicrophone(.speaking([Int16](repeating: 0, count: 1600)))
        let empty = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 0, channels: 0))
        let builtInFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let graphs = ScriptedMicrophones([
            .speaking([], format: empty),
            .speaking([Int16](repeating: 160, count: 4410), format: builtInFormat)
        ])
        let check = makeCheck(graph: {
            if !previous.didStart { return previous }
            return graphs.next()
        }, set: { [self] id in
            XCTAssertFalse(previous.isRunning, "The old input must be released before changing the default")
            current = id
            return true
        })
        check.start()
        try await waitUntil { check.phase == .listening }
        check.choose(builtIn.id)
        XCTAssertEqual(check.phase, .starting)
        XCTAssertEqual(check.level, 0)
        try await waitUntil { check.phase == .receiving }
        XCTAssertEqual(selection, [builtIn.id])
        XCTAssertEqual(check.inputName, "Built-in")
        XCTAssertEqual(delays, [.milliseconds(100)])
        XCTAssertEqual(graphs.started, 1)
        XCTAssertEqual(activity, [true])
        try await stop(check)
        XCTAssertEqual(activity, [true, false])
    }

    func testAsynchronousRouteCommitDoesNotStartOnOldInput() async throws {
        let graphs = ScriptedMicrophones([.speaking([Int16](repeating: 0, count: 1600))])
        let check = makeCheck(graph: { graphs.next() }, set: { _ in true }, pause: { [self] _ in
            XCTAssertEqual(graphs.started, 1)
            if delays.count == 2 { current = builtIn.id }
        })
        check.start()
        try await waitUntil { check.phase == .listening }
        check.choose(builtIn.id)
        try await waitUntil { check.phase == .listening && graphs.started == 2 }
        XCTAssertEqual(check.selectedInput, builtIn.id)
        XCTAssertEqual(delays, [.milliseconds(100), .milliseconds(250)])
        try await stop(check)
    }

    func testDeniedOrUnconfirmedSwitchNeverClaimsTheNewInput() async throws {
        for accepted in [false, true] {
            delays = []
            let graphs = ScriptedMicrophones([.speaking([Int16](repeating: 0, count: 1600))])
            let check = makeCheck(graph: { graphs.next() }, set: { _ in accepted })
            check.start()
            try await waitUntil { check.phase == .listening }
            check.choose(builtIn.id)
            try await waitUntil { if case .failed = check.phase { true } else { false } }
            XCTAssertEqual(check.inputName, "Headphones")
            XCTAssertEqual(graphs.started, 1)
            XCTAssertEqual(delays.count, accepted ? 4 : 0)
            try await stop(check)
        }
    }

    func testPersistentFailureStopsRetryingAndUserCanTryAgain() async throws {
        let empty = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 0, channels: 0))
        let bad = ScriptedMicrophone.Script.speaking([], format: empty)
        let graphs = ScriptedMicrophones(Array(repeating: bad, count: 5) + [
            .speaking([Int16](repeating: 600, count: 7 * 1600))
        ])
        let check = makeCheck(graph: { graphs.next() })
        check.start()
        try await waitUntil { if case .failed = check.phase { true } else { false } }
        guard case .failed(let explanation) = check.phase else { return XCTFail() }
        XCTAssertFalse(explanation.contains("CaptureError"))
        XCTAssertTrue(explanation.contains("Headphones"))
        XCTAssertEqual(delays.reduce(.zero, +), .seconds(2))
        XCTAssertEqual(graphs.started, 0)
        check.start()
        try await waitUntil { check.phase == .heard }
        XCTAssertEqual(graphs.started, 1, "identical consecutive buffers must count separately")
        try await stop(check)
    }

    func testUnplugAndRapidReselectionRetireTheOldTap() async throws {
        let old = ScriptedMicrophone(.sticking(after: [Int16](repeating: 160, count: 1600)))
        let replacement = ScriptedMicrophone(.speaking([Int16](repeating: 0, count: 1600)))
        let check = makeCheck(graph: { old.didStart ? replacement : old })
        check.start()
        try await waitUntil { check.phase == .receiving }
        current = builtIn.id
        check.refreshInputs()
        check.choose(headphones.id)
        check.choose(builtIn.id)
        try await waitUntil { check.phase == .listening }
        XCTAssertEqual(check.inputName, "Built-in")
        XCTAssertTrue(selection.isEmpty, "superseded switch must not change the Mac's default")
        XCTAssertFalse(old.isRunning)
        XCTAssertTrue(replacement.isRunning)
        XCTAssertEqual(check.level, 0)
        check.checkSignal(since: 0, generation: check.generation)
        XCTAssertEqual(check.phase, .quiet)
        try await stop(check)
        XCTAssertFalse(replacement.isRunning)
    }

    func testRouteChangesAfterOpenBeforeFirstBufferAndOldWatchdogCannotCancelTheReplacement() async throws {
        let first = ScriptedMicrophone(.speaking([]))
        let second = ScriptedMicrophone(.speaking([]))
        let check = makeCheck(graph: { first.didStart ? second : first })
        check.start()
        try await waitUntil { check.openedInput == self.headphones.id }
        XCTAssertEqual(check.phase, .starting)
        let old = check.generation
        current = builtIn.id
        check.refreshInputs()
        check.checkSignal(since: 0, generation: old)
        try await waitUntil { check.openedInput == self.builtIn.id }
        XCTAssertFalse(first.isRunning)
        XCTAssertTrue(second.isRunning)
        XCTAssertEqual(check.selectedInput, builtIn.id)
        check.checkSignal(since: 0, generation: old)
        XCTAssertEqual(check.phase, .starting)
        let replacement = check.generation
        check.stop()
        check.checkSignal(since: 0, generation: replacement)
        try await waitUntil { !check.isActive }
        XCTAssertFalse(second.isRunning)
        XCTAssertEqual(check.phase, .idle)
        XCTAssertEqual(activity, [true, false])
    }

    func testClosingDuringRouteWaitDoesNotStartAnotherGraph() async throws {
        let empty = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 0, channels: 0))
        let graphs = ScriptedMicrophones([.speaking([], format: empty), .speaking([])])
        let (resume, gate) = AsyncStream<Void>.makeStream()
        let check = makeCheck(graph: { graphs.next() }, pause: { _ in
            for await _ in resume { break }
        })
        check.start()
        try await waitUntil { !self.delays.isEmpty }
        check.stop()
        gate.finish()
        try await waitUntil { !check.isActive }
        check.refreshInputs()
        check.choose(builtIn.id)
        XCTAssertEqual(check.phase, .idle)
        XCTAssertTrue(selection.isEmpty)
        XCTAssertEqual(graphs.started, 0)
    }

    func testNoCallbacksAndBusyDictationDoNotPretendToListen() async throws {
        let silent = ScriptedMicrophone(.speaking([]))
        let check = makeCheck(graph: { silent })
        available = false
        check.start()
        try await waitUntil { if case .failed = check.phase { true } else { false } }
        XCTAssertFalse(silent.didStart)
        XCTAssertFalse(check.isActive)
        available = true
        check.start()
        try await waitUntil { silent.finished }
        XCTAssertEqual(check.phase, .starting)
        check.checkSignal(since: 0, generation: check.generation)
        try await waitUntil { !silent.isRunning && !check.isActive }
        guard case .failed(let reason) = check.phase else { return XCTFail() }
        XCTAssertTrue(reason.contains("No audio"))
        try await stop(check)
    }
}

/// Stop is synchronous on the meter actor. The owner chooses when to
/// release it, independently of microphone and scheduler timing.
private final class ClosingMeter: CaptureGraph {
    let source = ScriptedMicrophone(.speaking([Int16](repeating: 600, count: 7 * 1600)))
    let closing = DispatchSemaphore(value: 0)
    let allowClose = DispatchSemaphore(value: 0)
    var isRunning: Bool { source.isRunning }
    var hardwareFormat: AVAudioFormat { source.hardwareFormat }
    var notificationSource: AnyObject { source.notificationSource }

    func installTap(format: AVAudioFormat, deliver: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        try source.installTap(format: format, deliver: deliver)
    }
    func prepare() { source.prepare() }
    func start() throws { try source.start() }
    func stop() {
        closing.signal()
        XCTAssertEqual(allowClose.wait(timeout: .now() + 5), .success)
        source.stop()
    }
}
