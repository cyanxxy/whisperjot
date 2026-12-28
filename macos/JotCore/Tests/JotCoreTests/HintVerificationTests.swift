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

final class HintVerificationTests: XCTestCase {
    // Google AI Studio Transcribe, Interactions and API errors, checked
    // 2026-12-26. The injected URLProtocol never sends the synthetic audio.
    private func replay(_ group: String, count: Int, path: String? = nil) async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let path = try XCTUnwrap(path ?? ProcessInfo.processInfo.environment["JOT_HINT_CASES"])
        let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
        let source = try AppleSpeechTests.writeSilentCAF()
        let settings = SettingsStore()
        let dictionary = DictionaryStore()
        let defaults = UserDefaults.standard
        let keys = ["spokenLanguages", "dictionaryEntries", "smartTranscription", "endpointOverride", "transcribeModelOverride"]
        let previous = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, previous) { defaults.set(value, forKey: key) }
            ScriptedReplies.load([])
            XCTAssertNoThrow(try FileManager.default.removeItem(at: source))
        }
        for key in keys { defaults.removeObject(forKey: key) }
        let client = GeminiClient(apiKey: { "fixture" }, protocolClasses: [ScriptedReplies.self])
        let service = GeminiTranscriptionService(client: client)
        var checked = 0
        for (index, line) in lines.enumerated() {
            let item = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            guard item["group"] as? String == group else { continue }
            checked += 1
            let codes = try XCTUnwrap(item["codes"] as? [String])
            let name = "\(group) line \(index + 1), languages=\(codes)"
            settings.setSpokenLanguages(SpokenLanguages(codes))
            settings.setSmartTranscription(try XCTUnwrap(item["smart"] as? Bool))
            let terms = try XCTUnwrap(item["own"] as? [String])
            dictionary.save(terms.map { DictionaryEntry(term: $0) })
            let screen = try XCTUnwrap(item["screen"] as? [String])
            let rounds = try XCTUnwrap(item["rounds"] as? [[String: Any]])
            let replies: [ScriptedReplies.Reply] = try rounds.map {
                (try XCTUnwrap($0["status"] as? Int), [:], try XCTUnwrap($0["body"] as? String))
            }
            // Persist a refusal if the client makes an unplanned upload.
            ScriptedReplies.load(replies + Array(repeating: try XCTUnwrap(replies.last), count: 6))
            let outcome: String
            do {
                let heard = try await service.transcribe(audioURL: source, durationSeconds: 1,
                                                        context: DictationContext(screenTerms: screen))
                XCTAssertEqual(heard.rawTranscript, "heard", name)
                outcome = heard.isPartial ? "partial" : "ok"
            } catch TranscriptionError.auth {
                outcome = "auth"
            } catch TranscriptionError.badRequest {
                outcome = "bad"
            } catch TranscriptionError.rateLimitedDaily {
                outcome = "quota"
            }
            XCTAssertEqual(outcome, item["result"] as? String, name)
            XCTAssertEqual(ScriptedReplies.served, rounds.count, name)
            var audio: String?
            for (sent, expected) in zip(ScriptedReplies.bodies, rounds) {
                let body = try request(sent)
                let input = try XCTUnwrap(body["input"] as? [[String: Any]])
                let encoded = try XCTUnwrap(input.first?["data"] as? String)
                if audio == nil { audio = encoded }
                XCTAssertFalse(encoded.isEmpty)
                XCTAssertEqual(encoded, audio, name)
                XCTAssertEqual(config(body), expected["config"] as? NSDictionary, name)
                XCTAssertEqual(body["continuation_token"] as? String ?? "", expected["token"] as? String, name)
            }
            let follow = try XCTUnwrap(item["follow"] as? [NSDictionary])
            for (step, expected) in follow.enumerated() {
                if step == 1 { dictionary.save([DictionaryEntry(term: "Edited")]) }
                ScriptedReplies.load([(200, [:], try XCTUnwrap(item["ok"] as? String))])
                _ = try await service.transcribe(audioURL: source, durationSeconds: 1,
                                                 context: DictationContext(screenTerms: ["Later"]))
                let sent = try XCTUnwrap(ScriptedReplies.bodies.first)
                XCTAssertEqual(config(try request(sent)), expected, "\(name), probe \(step)")
            }
        }
        XCTAssertEqual(checked, count)
    }

    private func request(_ sent: String) throws -> [String: Any] {
        let data = try XCTUnwrap(sent.data(using: .isoLatin1))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func config(_ body: [String: Any]) -> NSDictionary {
        let generation = body["generation_config"] as? [String: Any]
        return generation?["transcription_config"] as? NSDictionary ?? [:]
    }

    func testMediaAndQuotaStopAtEveryHintCombination() async throws {
        let root = ProcessInfo.processInfo.environment["JOT_LIFECYCLE_CASES"]
        try XCTSkipIf(root == nil, "Run scripts/verify-dictation.sh for the refusal matrix")
        let file = URL(fileURLWithPath: try XCTUnwrap(root)).appendingPathComponent("refusals.jsonl")
        try await replay("stop", count: 12, path: file.path)
    }

    func testCombinedFallbackAndLaterDictations() async throws { try await replay("fallback", count: 608) }
    func testRemovingAnAbsentLocaleDoesNotRepeatTheUpload() async throws { try await replay("locale", count: 15) }
    func testNoUsableLocalePreservesSmartModeOnSecondChance() async throws { try await replay("mode", count: 15) }
    func testUnsupportedMediaStopsImmediately() async throws { try await replay("media", count: 1) }
    func testDailyQuotaStopsEvenWithShortRetryHint() async throws { try await replay("quota", count: 1) }
    func testComposedRequestBoundIsReachable() async throws { try await replay("bound", count: 1) }
}
