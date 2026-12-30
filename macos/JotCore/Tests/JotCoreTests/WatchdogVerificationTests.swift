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

@preconcurrency import AVFoundation
import Synchronization
import XCTest
@testable import JotCore

private final class StartupTrace: Sendable {
    let starts = Mutex(0)
    let failures = Mutex(0)
    let frames = Mutex(0)
}

/// Supply exactly one distinct buffer during start, or let the test deliver
/// it once start has returned. Apple AVAudioEngine.start reference reviewed
/// 2026-12-26. The timing during start is a conditional hardware assumption.
private final class StartupGraph: CaptureGraph {
    private struct State {
        var running = false
        var send: (@Sendable (AVAudioPCMBuffer) -> Void)?
    }
    private let state = Mutex(State())
    private let trace: StartupTrace
    private let early: Bool
    let hardwareFormat: AVAudioFormat

    init(_ format: AVAudioFormat, trace: StartupTrace, early: Bool) {
        hardwareFormat = format
        self.trace = trace
        self.early = early
    }

    var isRunning: Bool { state.withLock { $0.running } }
    var notificationSource: AnyObject { self }

    func prepare() {}
    func installTap(format: AVAudioFormat, deliver: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        state.withLock { $0.send = deliver }
    }

    func start() throws {
        trace.starts.withLock { $0 += 1 }
        state.withLock { $0.running = true }
        if early { try deliver() }
    }

    func deliver() throws {
        let marker = trace.starts.withLock { $0 }
        guard let send = state.withLock({ $0.send }),
              let buffer = AVAudioPCMBuffer(pcmFormat: hardwareFormat, frameCapacity: 1_600),
              let data = buffer.floatChannelData?[0] else { throw CocoaError(.fileReadUnknown) }
        buffer.frameLength = 1_600
        for index in 0..<1_600 { data[index] = Float(marker) / 40 }
        send(buffer)
    }

    func stop() { state.withLock { $0 = State() } }
}

@MainActor
final class WatchdogVerificationTests: RetryFixture {
    func testWarmGraphAndRouteChanges() {
        let devices: [AudioDeviceID?] = [nil, 1, 2]
        let rates: [Double?] = [nil, 16_000, 24_000, 44_100, 48_000]
        for old in devices {
            for new in devices {
                for built in rates {
                    for current in rates {
                        let same = WarmGraphCheck.isReusable(prewarmedDevice: old, sessionDevice: new,
                                                             builtSampleRate: built, currentSampleRate: current)
                        let changed = built != nil && current != nil && built != current
                        XCTAssertEqual(same, old == new && !changed)
                    }
                }
                for mask in 0..<8 {
                    for count in 0...6 {
                        let result = ConfigurationChangeResponse.decide(
                            stopping: mask & 1 != 0, fromCurrentEngine: mask & 2 != 0, engineRunning: mask & 4 != 0,
                            rebuildsSoFar: count, maxRebuilds: 5, sessionDevice: old, currentDefault: new)
                        let active: ConfigurationChangeResponse = count >= 5 ? .giveUp : .rebuild(deviceChanged: old != new)
                        XCTAssertEqual(result, mask == 2 ? active : .ignore)
                    }
                }
            }
        }
    }

    func testCurrentGenerationOwnsOnlyItsFirstBufferTimer() {
        for generation in UInt64(1)...8 {
            for armed in 1...generation {
                for delivered in 0...generation {
                    for count in 0...3 {
                        for stopping in [false, true] {
                            let result = FirstBufferWatchdog.decide(
                                stopping: stopping, armedGeneration: armed, currentGeneration: generation,
                                deliveredGeneration: delivered, restartsSoFar: count)
                            let missing = !stopping && generation == armed && delivered != generation
                            let expected: FirstBufferWatchdog.Decision = count < 2 ? .restart : .giveUp
                            XCTAssertEqual(result, missing ? expected : .fine)
                        }
                    }
                }
            }
        }
    }

    private enum Arrival: String { case during, after, absent, duringRestart }

    private func check(_ timing: Arrival) async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let trace = StartupTrace()
        let first = StartupGraph(format, trace: trace, early: timing == .during)
        let engine = AudioCaptureEngine(makeGraph: {
            if trace.starts.withLock({ $0 }) == 0 { return first }
            return StartupGraph(format, trace: trace, early: timing == .during || timing == .duringRestart)
        }, stallAfter: 60)
        engine.onEngineDied = { _ in trace.failures.withLock { $0 += 1 } }
        let url = root.appendingPathComponent(timing.rawValue + ".caf")
        try engine.start(writingTo: url, pcmSink: { data in trace.frames.withLock { $0 += data.count / 2 } })
        if timing == .after { try first.deliver() }

        // All real first-buffer deadlines are <= 2 s. Keep the 60 s stall
        // detector out of this window. Stop the replay at the fifth start.
        let seconds = timing == .absent ? 10 : (timing == .duringRestart ? 5 : 3)
        let limit = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < limit && trace.starts.withLock({ $0 }) < 5
                && trace.failures.withLock({ $0 }) == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let result = await engine.stop()
        let starts = trace.starts.withLock { $0 }
        let failures = trace.failures.withLock { $0 }
        XCTAssertEqual(result.framesWritten, Int64(trace.frames.withLock { $0 }))
        XCTAssertEqual(result.framesWritten, timing == .absent ? 0 : 1_600)
        XCTAssertTrue(result.gapMarkers.isEmpty)
        XCTAssertEqual(failures, timing == .absent ? 1 : 0)
        let expectedStarts = timing == .absent ? 3 : (timing == .duringRestart ? 2 : 1)
        XCTAssertEqual(starts, expectedStarts,
                       "arrival=\(timing), frames=\(result.framesWritten), gaps=\(result.gapMarkers)")
    }

    func testNoSignalStopsAfterTwoRestarts() async throws { try await check(.absent) }
    func testSignalAfterStartSatisfiesWatchdog() async throws { try await check(.after) }
    func testSignalDuringRestartSatisfiesWatchdog() async throws { try await check(.duringRestart) }
    func testSignalDuringStartSatisfiesWatchdog() async throws { try await check(.during) }
}
