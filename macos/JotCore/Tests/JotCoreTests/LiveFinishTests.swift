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

import Foundation
import Synchronization
import XCTest
@testable import JotCore

private struct ProbeDialect: LiveDialect {
    func audioFrame(_ pcm: Data) -> LiveFrame { .binary(pcm) }
    func turnEndFrames() -> [LiveFrame] { [.binary(Data([9]))] }
    func decode(_ data: Data) -> [LiveEvent] {
        data == Data([0]) ? [.setupComplete] : [.final("words"), .turnComplete]
    }
}

private actor ProbeSocket: LiveTransport {
    let fail: Bool
    var reads = 0
    let (reply, sendReply) = AsyncStream<Void>.makeStream()
    let (decoded, confirm) = AsyncStream<Void>.makeStream()
    init(fail: Bool) { self.fail = fail }
    func connect() async throws {}
    nonisolated func close() { sendReply.finish(); confirm.finish() }
    func send(_ data: Data) async throws {
        guard data == Data([9]) else { return }
        if fail {
            sendReply.yield(())
            for await _ in decoded { break }
            throw URLError(.networkConnectionLost)
        }
        try await Task.sleep(for: .seconds(5))
        sendReply.yield(())
    }
    func receive() async throws -> Data {
        reads += 1
        if reads == 1 { return Data([0]) }
        if reads == 3 { confirm.yield(()) } // previous decode has returned
        for await _ in reply { return Data([1]) }
        throw CancellationError()
    }
}

/// Milliseconds from activityEnd. A new receive proves the preceding frame
/// has been processed, so the clock never runs ahead of the session actor.
private actor TimedGeminiSocket: LiveTransport {
    private let (inbox, incoming) = AsyncStream<Data>.makeStream()
    private var frames: [(Int, String)]
    private var setup = false
    private var ended = false
    private var waiting = false
    private let origin = ContinuousClock.now
    private let milliseconds = Atomic<Int>(0)
    private let revokedAt: Int

    init(_ frames: [(Int, String)], revokedAt: Int = .max) {
        self.frames = frames
        self.revokedAt = revokedAt
    }

    nonisolated var elapsed: Int { milliseconds.load(ordering: .relaxed) }
    nonisolated var isAuthorized: Bool { elapsed < revokedAt }
    nonisolated var clock: LiveTranscriptionSession.FinishClock {
        .init(now: { self.origin + .milliseconds(self.elapsed) },
              sleepUntil: { await self.advance(to: $0) })
    }

    func connect() async throws {}
    nonisolated func close() { incoming.finish() }

    func send(_ data: Data) async throws {
        if LiveTranscriptionSessionTests.FakeTransport.kind(of: data) == "activityEnd" { ended = true }
    }

    func receive() async throws -> Data {
        if !setup {
            setup = true
            return Data(#"{"setupComplete":{}}"#.utf8)
        }
        waiting = true
        for await frame in inbox { return frame }
        throw CancellationError()
    }

    private func advance(to deadline: ContinuousClock.Instant) {
        guard ended, waiting else { return }
        if let (time, frame) = frames.first, origin + .milliseconds(time) <= deadline {
            frames.removeFirst()
            milliseconds.store(time, ordering: .relaxed)
            waiting = false
            incoming.yield(Data(frame.utf8))
        } else {
            let (seconds, attoseconds) = (deadline - origin).components
            milliseconds.store(Int(seconds * 1000 + attoseconds / 1_000_000_000_000_000), ordering: .relaxed)
        }
    }
}

@MainActor final class LiveFinishTests: XCTestCase {
    private func finish(_ socket: TimedGeminiSocket, smart: Bool = true) async throws -> LiveOutcome {
        let dialect = GeminiLiveDialect(setup: LiveSetup(smart: smart))
        let session = LiveTranscriptionSession(transport: socket, dialect: dialect, clock: socket.clock)
        try await session.start()
        session.enqueue(Data([1, 2]))
        return await session.finish()
    }

    func testPendingTurnCancelsGenerationGraceUntilIdle() async throws {
        for snake in [false, true] {
            let socket = TimedGeminiSocket([
                (0, #"{"serverContent":{"inputTranscription":{"text":"prefix"},"generationComplete":true}}"#),
                (250, snake
                    ? #"{"server_content":{"turn_complete":true,"interaction_status":"IN_PROGRESS"}}"#
                    : #"{"serverContent":{"turnComplete":true,"interactionStatus":"IN_PROGRESS"}}"#),
                (900, #"{"serverContent":{"interimInputTranscription":{"text":"preview"}}}"#),
                (1000, #"{"serverContent":{"inputTranscription":{"text":"replacement"}}}"#),
                (1100, snake
                    ? #"{"server_content":{"turn_complete":true,"interaction_status":"IDLE"}}"#
                    : #"{"serverContent":{"turnComplete":true,"interactionStatus":"IDLE"}}"#),
            ])
            let outcome = try await finish(socket)
            XCTAssertEqual(outcome, .completed("replacement"))
            XCTAssertGreaterThanOrEqual(socket.elapsed, 1450)
            XCTAssertLessThan(socket.elapsed, 1500)
        }
    }

    func testPendingTurnAndLateIdleShareTheOriginalDeadline() async throws {
        for idle in [false, true] {
            var script = [
                (0, #"{"serverContent":{"inputTranscription":{"text":"prefix"},"generationComplete":true}}"#),
                (250, #"{"serverContent":{"turnComplete":true,"interactionStatus":"IN_PROGRESS"}}"#),
            ]
            if idle { script.append((7800, #"{"serverContent":{"turnComplete":true,"interactionStatus":"IDLE"}}"#)) }
            let socket = TimedGeminiSocket(script)
            guard case .unusable = try await finish(socket) else { return XCTFail("Accepted unsettled text") }
            XCTAssertEqual(socket.elapsed, 8000)
        }
    }

    func testMalformedReplacementDuringGraceDisqualifiesTheTurn() async throws {
        for smart in [false, true] {
            let socket = TimedGeminiSocket([
                (0, #"{"serverContent":{"inputTranscription":{"text":"prefix"},"turnComplete":true}}"#),
                (250, #"{"server_content":{"input_transcription":{"text":7}}}"#),
            ])
            guard case .unusable = try await finish(socket, smart: smart) else { return XCTFail("Accepted bad final") }
            XCTAssertEqual(socket.elapsed, 250)
        }
    }

    func testRevocationDuringGraceDiscardsAnOtherwiseCompleteTurn() async throws {
        let socket = TimedGeminiSocket([
            (0, #"{"serverContent":{"inputTranscription":{"text":"transcript"},"turnComplete":true}}"#),
        ], revokedAt: 200)
        guard case .unusable = try await finish(socket) else { return XCTFail("Accepted a revoked stream") }
        XCTAssertLessThan(socket.elapsed, 350)
    }

    func testFailedEndMustFallBack() async throws {
        let session = LiveTranscriptionSession(transport: ProbeSocket(fail: true), dialect: ProbeDialect())
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let live = LiveTranscriber(session: session, modelID: "probe", replacementRules: { [] },
                                   stats: LiveStats(defaults: defaults))
        try await live.begin()
        live.enqueue(Data([1, 2]))
        let result = await live.finish(deadline: 1, framesWritten: 1)
        XCTAssertNil(result?.rawTranscript, "end send threw")
    }

    func testTotalDeadline() async throws {
        let session = LiveTranscriptionSession(transport: ProbeSocket(fail: false), dialect: ProbeDialect())
        try await session.start()
        session.enqueue(Data([1, 2]))
        let start = ContinuousClock.now
        let result = await session.finish(deadline: 0.05)
        guard case .unusable = result else { return XCTFail("late result: \(result)") }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2), "outcome \(result)")
    }
}
