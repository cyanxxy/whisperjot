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

import XCTest
@testable import JotCore

private struct LifecycleCases: Decodable {
    struct Interruption: Decodable {
        let order, stage: String
    }
    struct Turn: Decodable {
        let smart: Bool
        let updates: String
        let text: String?
    }
    let breaks: [Interruption]
    let turns: [Turn]

    static func load() throws -> Self {
        let root = ProcessInfo.processInfo.environment["JOT_LIFECYCLE_CASES"]
        try XCTSkipIf(root == nil, "Run scripts/verify-dictation.sh for the Lean fixtures")
        let url = URL(fileURLWithPath: try XCTUnwrap(root)).appendingPathComponent("cases.json")
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
}

@MainActor
final class LifecycleVerificationTests: RetryFixture {
    // Google AI Studio Live Transcribe, checked 2026-12-28. Feed ordered
    // input updates after the end frame. A preview never counts as a final.
    func testOrderedLiveTurns() async throws {
        let cases = try LifecycleCases.load().turns
        XCTAssertEqual(cases.count, 170)
        for row in cases {
            let frames = try row.updates.map { update -> Data in
                let field = update == "P" ? "interimInputTranscription" : "inputTranscription"
                let body = update == "X" ? [:] : ["text": String(update)]
                return try JSONSerialization.data(withJSONObject: ["serverContent": [field: body]])
            }
            let socket = LiveTranscriptionSessionTests.FakeTransport(
                script: [Data(#"{"setupComplete":{}}"#.utf8)],
                afterEnd: frames + [LiveTranscriptionSessionTests.turnCompleteFrame()]
            )
            let session = LiveTranscriptionSession(transport: socket, setup: LiveSetup(smart: row.smart))
            session.enqueue(Data(repeating: 1, count: 8))
            try await session.start()
            let result = await session.finish(deadline: 2)
            let accepted = await session.acceptedBytes
            XCTAssertEqual(accepted, 8)
            XCTAssertEqual(socket.closeCount, 1)
            let trace = "smart=\(row.smart), updates=\(row.updates)"
            switch result {
            case .unusable(let reason):
                XCTAssertNil(row.text, trace)
                XCTAssertEqual(reason, "final transcript was empty", trace)
            case .cleared:
                XCTAssertTrue(row.smart, trace)
                XCTAssertEqual(row.text, "", trace)
            case .completed(let text):
                XCTAssertFalse(text.isEmpty, trace)
                XCTAssertEqual(text, row.text, trace)
            case .cancelled: XCTFail(trace)
            }
        }
    }

    private func waitFor(_ predicate: () -> Bool) async throws {
        let limit = ContinuousClock.now.advanced(by: .seconds(5))
        while !predicate() {
            if ContinuousClock.now >= limit { throw TranscriptionError.timeout }
            await Task.yield()
        }
    }

    func testRepeatedSleepAndWakeAroundStop() async throws {
        let cases = try LifecycleCases.load().breaks
        XCTAssertEqual(cases.count, 160)
        for row in cases {
            let capture = DictationCoordinatorTests.FakeCapture()
            let insertion = DictationCoordinatorTests.FakeInserter()
            let db = try XCTUnwrap(store)
            let service = ScriptedTranscription()
            let queue = RetryQueue(store: db, transcription: service, isOnline: { true },
                                   audioRetentionDays: { 0 }, currentProvider: { .gemini })
            let c = DictationCoordinator(
                audioFactory: { capture }, transcription: service, insertion: insertion,
                noiseHandlingEnabled: { false }, currentProvider: { .gemini }, secureInputActive: { false }
            )
            c.retryQueue = queue
            c.onSessionUpdate = { db.upsert(meta: $0, folder: $1) }
            XCTAssertTrue(c.handle(.begin), row.order)
            try await waitFor { capture.started }
            let folder = try XCTUnwrap(c.activeSessionFolder)
            let audio = FileLayout.audioCAF(in: folder)
            let samples = Data(repeating: 1, count: 32_000)
            try samples.write(to: audio)
            // Do not yield to the stop continuation until the last command.
            for event in row.order {
                switch event {
                case "S": c.prepareForSleep()
                case "W": c.didWake()
                case "F": c.handle(.finalize)
                case "Q": c.beginTermination()
                default: XCTFail(row.order)
                }
            }
            try await waitFor { !c.needsTerminationGrace }
            XCTAssertEqual(capture.stopCount, 1, row.order)
            let saved = row.stage == "saved"
            if saved {
                XCTAssertEqual(meta(folder).status, .recorded, row.order)
                XCTAssertFalse(c.handle(.begin), row.order)
            } else {
                XCTAssertEqual(c.state, .done(.queuedForRetry), row.order)
                XCTAssertTrue(c.queuedForSleep, row.order)
            }
            if row.stage == "queued" {
                try await waitFor { self.meta(folder).status == .recovered }
            } else {
                await queue.drain()
                XCTAssertEqual(service.callCount, 0, row.order)
            }
            c.didWake()
            c.didWake()
            if !saved { try await waitFor { self.meta(folder).status == .recovered } }
            await queue.drain()
            XCTAssertEqual(service.callCount, saved ? 0 : 1, row.order)
            XCTAssertNil(insertion.insertedText, row.order)
            XCTAssertNil(c.lastResult, row.order)
            XCTAssertEqual(try Data(contentsOf: audio), samples, row.order)
            XCTAssertTrue(db.deleteAll(removeFolders: true))
        }
    }
}
