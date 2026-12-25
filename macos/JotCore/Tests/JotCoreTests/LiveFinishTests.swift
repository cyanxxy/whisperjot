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
        try await Task.sleep(for: .milliseconds(200))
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

@MainActor final class LiveFinishTests: XCTestCase {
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
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(180), "outcome \(result)")
    }
}
