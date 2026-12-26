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

final class ContinuationVerificationTests: XCTestCase {
    // Google AI Studio Interactions API, checked 2026-12-26. The expected
    // request includes the latest opaque token and the original audio.
    func testEveryReplyScriptThroughTheClient() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["JOT_INTERACTION_CASES"])
        let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 2179)
        let client = GeminiClient(apiKey: { "fixture" }, protocolClasses: [ScriptedReplies.self])
        for line in lines {
            let item = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            let name = try XCTUnwrap(item["name"] as? String)
            let rounds = try XCTUnwrap(item["rounds"] as? [[String: Any]])
            let verdict = try XCTUnwrap(item["verdict"] as? String)
            let replies: [ScriptedReplies.Reply] = try rounds.map {
                (try XCTUnwrap($0["status"] as? Int), [:], try XCTUnwrap($0["body"] as? String))
            }
            // Count an unplanned extra request even if it would otherwise
            // fail and silently return the same partial transcript.
            ScriptedReplies.load(replies + [(503, [:], "{}")])
            do {
                let heard = try await client.transcribeInteraction(
                    audio: Data([1, 2, 3, 4]), mimeType: "audio/wav", model: "fixture",
                    endpoint: GeminiConfig().endpoint, mode: .smart, customVocabulary: ["Spanner"],
                    languageCodes: ["en"], deadline: 32)
                XCTAssertEqual(heard.text, item["text"] as? String, name)
                XCTAssertEqual(heard.isPartial ? "partial" : "complete", verdict, name)
            } catch is TranscriptionError {
                XCTAssertEqual(verdict, "error", name)
            }
            XCTAssertEqual(ScriptedReplies.served, rounds.count, name)
            for (sent, round) in zip(ScriptedReplies.bodies, rounds) {
                let data = try XCTUnwrap(sent.data(using: .isoLatin1))
                let request = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary)
                XCTAssertEqual(request, round["request"] as? NSDictionary, name)
            }
        }
    }

    func testCancellationPropagatesAtEveryRound() async {
        for stop in 0...4 {
            var sends = 0
            do {
                _ = try await GeminiClient.continuedInteraction(deadline: 32) { _, _ in
                    sends += 1
                    if sends == stop + 1 { throw CancellationError() }
                    return .init(text: "first", continuationToken: "next")
                }
                XCTFail("returned a transcript after cancellation at round \(stop)")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            XCTAssertEqual(sends, stop + 1)
        }
    }

    func testDeadlineAndRetryBoundaries() async throws {
        for elapsed in [0.0, 29.0, 29.999, 30, 30.001, 32, 33] {
            var now = Date(timeIntervalSinceReferenceDate: 0)
            var budgets: [Double] = []
            let heard = try await GeminiClient.continuedInteraction(deadline: 32, clock: { now }) { token, remaining in
                budgets.append(remaining)
                now.addTimeInterval(elapsed)
                return token == nil ? .init(text: "one", continuationToken: "t") : .init(text: "two", continuationToken: nil)
            }
            XCTAssertEqual(budgets, elapsed < 30 ? [32, 32 - elapsed] : [32])
            XCTAssertEqual(heard, EngineTranscript(text: elapsed < 30 ? "one two" : "one", isPartial: elapsed >= 30))
            for wait in 0...9 {
                let allowed = wait <= 8 && elapsed + Double(wait) < 32
                XCTAssertEqual(EngineHTTP.inlineWait(retryAfter: Double(wait), elapsed: elapsed, deadline: 32),
                               allowed ? Double(wait) : nil)
            }
        }
    }

    func testCanonicalSpellingsProduceEquivalentJoins() async throws {
        for tail in ["é", "e\u{301}"] {
            let heard = try await GeminiClient.continuedInteraction(deadline: 32) { token, _ in
                token == nil ? .init(text: "caf", continuationToken: "t") : .init(text: tail, continuationToken: nil)
            }
            XCTAssertEqual(heard.text, "café")
        }
    }
}
