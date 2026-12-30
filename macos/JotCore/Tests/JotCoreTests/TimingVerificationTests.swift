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

// Apple URLProtocol.startLoading and UnsafeCurrentTask.cancel, reviewed
// 2026-12-26. Distinguish request construction from reaching the transport.
private final class TimingTransport: URLProtocol {
    static let starts = Mutex<[String: Int]>([:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let count = Self.starts.withLock { starts in
            starts[url.path, default: 0] += 1
            return starts[url.path] ?? 0
        }
        let code = count == 1 ? 429 : 200
        let headers = ["Retry-After": "1"]
        if let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class BudgetEngine: TranscriptionEngine {
    let modelID = "fixture"
    let budgets = Mutex<[TimeInterval]>([])

    func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        let attempt = budgets.withLock {
            $0.append(deadline)
            return $0.count
        }
        switch attempt {
        case 1: throw TranscriptionError.network("reset")
        case 2: return " "
        default: return "last"
        }
    }
}

final class TimingVerificationTests: XCTestCase {
    func testEachAttemptGetsItsOwnDeadline() async throws {
        let engine = BudgetEngine()
        let service = EngineTranscriptionService(engine: engine)
        let answer = try await service.transcribe(audioURL: URL(fileURLWithPath: "/dev/null"),
                                                  durationSeconds: 8, context: DictationContext())
        XCTAssertEqual(answer.rawTranscript, "last")
        XCTAssertEqual(engine.budgets.withLock { $0 }, [32, 32, 32])
    }

    func testInlineWaitRequiresSpaceForTheNextRequest() {
        for elapsed in [0, 1000, 23999, 24000, 26999, 29000, 29999, 30000, 30001, 31000, 31999] {
            for wait in -1...9 {
                let actual = EngineHTTP.inlineWait(retryAfter: Double(wait), elapsed: Double(elapsed) / 1000, deadline: 32)
                let allowed = wait >= 0 && wait <= 8 && elapsed + wait * 1000 < 32000
                XCTAssertEqual(actual, allowed ? Double(wait) : nil, "elapsed=\(elapsed), wait=\(wait)")
            }
        }
    }

    // The injected clock is now a ContinuousClock.Instant. Vary the
    // duration of both rounds, including a wake at exactly two seconds left.
    func testContinuationSpendsOneMonotonicBudget() async throws {
        for first in [0, 1000, 27000, 28000, 29000, 29999, 30000, 30001, 31999] {
            for second in [0, 1, 999, 1000, 2000, 3000, 60000] {
                var instant = ContinuousClock.now
                var budgets = [Int]()
                let answer = try await GeminiClient.continuedInteraction(deadline: 32, clock: { instant }) { _, remaining in
                    budgets.append(Int((remaining * 1000).rounded()))
                    instant += .milliseconds(budgets.count == 1 ? first : second)
                    return .init(text: "word", continuationToken: budgets.count < 3 ? "next" : nil)
                }
                let expected = [0, first, first + second].filter { $0 < 30000 }.map { 32000 - $0 }
                XCTAssertEqual(budgets, expected)
                // Admitting a send gives it the remaining budget. A handler
                // that returns buffered data after expiry cannot add words.
                let accepted = [first, first + second, first + 2 * second].prefix(expected.count).filter { $0 < 32000 }
                XCTAssertEqual(answer.text, Array(repeating: "word", count: accepted.count).joined(separator: " "))
                XCTAssertEqual(answer.isPartial, accepted.count < 3)
            }
        }
    }

    func testCancellationBeatsPartialSalvageAfterTransportError() async {
        let task = Task {
            try await GeminiClient.continuedInteraction(deadline: 32) { token, _ in
                if token == nil { return .init(text: "first", continuationToken: "next") }
                withUnsafeCurrentTask { $0?.cancel() }
                throw TranscriptionError.network("cancelled transport")
            }
        }
        guard case .failure(let error) = await task.result, error is CancellationError else {
            return XCTFail("Cancelled continuation returned partial words or a transport error")
        }
    }

    func testCancellationOnReplyStopsNewContinuations() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        var violations = [String]()
        for cancelAt in 1...5 {
            for final in [false, true] {
                let task = Task {
                    var sent = 0
                    do {
                        _ = try await GeminiClient.continuedInteraction(deadline: 32) { _, _ in
                            sent += 1
                            if sent == cancelAt { withUnsafeCurrentTask { $0?.cancel() } }
                            let done = sent == 5 || sent == cancelAt && final
                            return .init(text: "words", continuationToken: done ? nil : "next")
                        }
                        return (sent, false)
                    } catch {
                        return (sent, error is CancellationError)
                    }
                }
                let (calls, cancelled) = await task.value
                if !cancelled || calls > cancelAt {
                    violations.append("round=\(cancelAt), final=\(final), sent=\(calls), cancelled=\(cancelled)")
                }
            }
        }
        XCTAssertTrue(violations.isEmpty, "\(violations.count)/10 returned or continued: \(violations.prefix(3))")
    }

    func testAnInterruptedRateLimitWaitCannotScheduleAnotherRequest() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        TimingTransport.starts.withLock { $0 = [:] }
        let constructed = Mutex(0)
        let client = EngineHTTP(auth: {
            constructed.withLock { $0 += 1 }
            return [:]
        }, protocolClasses: [TimingTransport.self])
        var success = 0
        for i in 0..<32 {
            let url = try XCTUnwrap(URL(string: "https://fixture.invalid/retry/\(i)"))
            let task = Task {
                try await client.post(url, body: Data([1]), contentType: "audio/wav", deadline: 32,
                                      label: "fixture", waitsOnce: { _, _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return true
                }, error: { _, _ in .rateLimitedTransient })
            }
            if case .success = await task.result { success += 1 }
        }
        let prepared = constructed.withLock { $0 }
        let sent = TimingTransport.starts.withLock { $0.values.reduce(0, +) }
        XCTAssertTrue(prepared == 32 && sent == 32 && success == 0,
                      "32 cancelled waits, prepared=\(prepared), reached protocol=\(sent), returned=\(success)")
    }

    func testFirstAnswerWinsForAllResolutionOrders() async throws {
        for first in 0..<3 {
            for second in 0..<3 where first != second {
                for parked in [false, true] {
                    let latch = BoundedResult<Int>()
                    let waiter = parked ? Task { await latch.wait() } : nil
                    await latch.resolve(first)
                    await latch.resolve(second)
                    await latch.resolve(3 - first - second)
                    let value = await latch.wait()
                    XCTAssertEqual(value, first)
                    if let waiter {
                        let delivered = await waiter.value
                        XCTAssertEqual(delivered, first)
                    }
                }
            }
        }
    }
}

private final class WaitingService: TranscriptionServicing {
    let waiting = Mutex(false)
    let ended = Mutex(false)
    let built = Mutex(0)
    let url: URL

    init(url: URL) { self.url = url }

    func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
        defer { ended.withLock { $0 = true } }
        let http = EngineHTTP(auth: { [self] in
            built.withLock { $0 += 1 }
            return [:]
        }, protocolClasses: [TimingTransport.self])
        _ = try await http.post(url, body: Data(contentsOf: audioURL), contentType: "audio/wav", deadline: 32,
                                label: "fixture", waitsOnce: { [self] status, _ in
            waiting.withLock { $0 = true }
            return status == 429
        }, error: { _, _ in .rateLimitedTransient })
        return TranscriptionResult(rawTranscript: "late", cleanedTranscript: "late", modelID: "test")
    }
}

@MainActor
final class CancelTimingVerificationTests: RetryFixture {
    func testEscWhileWaitingForRateLimitStopsTheUpload() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        var repeats = 0, delivered = 0
        for index in 0..<12 {
            let url = try XCTUnwrap(URL(string: "https://fixture.invalid/session/\(index)"))
            let service = WaitingService(url: url)
            let capture = DictationCoordinatorTests.FakeCapture()
            let insert = DictationCoordinatorTests.FakeInserter()
            let c = DictationCoordinator(audioFactory: { capture }, transcription: service, insertion: insert,
                                         noiseHandlingEnabled: { false }, currentProvider: { .gemini }, secureInputActive: { false })
            XCTAssertTrue(c.handle(.begin))
            let folder = try XCTUnwrap(c.activeSessionFolder)
            let limit = ContinuousClock.now.advanced(by: .seconds(5))
            while !capture.started && ContinuousClock.now < limit { await Task.yield() }
            XCTAssertTrue(capture.started)
            try Data(repeating: 1, count: 32_000).write(to: FileLayout.audioCAF(in: folder))
            c.handle(.finalize)
            while !service.waiting.withLock({ $0 }) && ContinuousClock.now < limit { await Task.yield() }
            XCTAssertTrue(service.waiting.withLock { $0 })
            XCTAssertEqual(c.state, .transcribing)
            XCTAssertTrue(c.handle(.cancel))
            while !service.ended.withLock({ $0 }) && ContinuousClock.now < limit { await Task.yield() }
            XCTAssertTrue(service.ended.withLock { $0 })
            await c.prepareForTermination()
            XCTAssertEqual(c.state, .cancelled)
            XCTAssertNil(insert.insertedText)
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
            if service.built.withLock({ $0 }) > 1 { repeats += 1 }
            if TimingTransport.starts.withLock({ $0[url.path, default: 0] }) > 1 { delivered += 1 }
        }
        XCTAssertEqual(repeats, 0, "\(repeats)/12 Esc cases prepared a second send, \(delivered) reached the protocol")
    }
}
