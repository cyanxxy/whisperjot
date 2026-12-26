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

import XCTest
@testable import JotCore

/// The F9a second chance: one re-send after an empty answer on real audio.
/// Only a SUCCESSFUL empty answer may become `.emptyTranscript` — that error
/// routes to the silence path, which can discard the recording.
final class EmptyTranscriptSecondChanceTests: XCTestCase {

    final class Counter: @unchecked Sendable { var value = 0 }

    private func run(
        duration: Double = 3.0,
        primary: String = "",
        resend: Result<String, TranscriptionError>,
        resendCalls: Counter? = nil
    ) async throws -> String {
        try await GeminiTranscriptionService.transcriptWithSecondChance(
            durationSeconds: duration,
            primary: { EngineTranscript(text: primary) },
            resend: {
                resendCalls?.value += 1
                return EngineTranscript(text: try resend.get())
            }
        ).text
    }

    private func assertThrows(_ expected: TranscriptionError, resend: TranscriptionError,
                              file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await run(resend: .failure(resend))
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? TranscriptionError, expected, file: file, line: line)
        }
    }

    /// The bug: going offline between the two sends used to read as "empty",
    /// which sent the dictation down the silence path instead of the retry queue.
    func testResendErrorsPropagateInsteadOfReadingAsEmpty() async {
        await assertThrows(.offline, resend: .offline)
        await assertThrows(.timeout, resend: .timeout)
        await assertThrows(.auth, resend: .auth)
        await assertThrows(.rateLimitedTransient, resend: .rateLimitedTransient)
        await assertThrows(.rateLimitedDaily, resend: .rateLimitedDaily)
        await assertThrows(.network("reset"), resend: .network("reset"))
    }

    func testSuccessfulEmptyResendIsEmptyTranscript() async {
        await assertThrows(.emptyTranscript, resend: .emptyTranscript)
        do {
            _ = try await run(resend: .success("  \n"))
            XCTFail("whitespace is empty")
        } catch {
            XCTAssertEqual(error as? TranscriptionError, .emptyTranscript)
        }
    }

    func testResendThatHearsSomethingWins() async throws {
        let text = try await run(resend: .success("  hello there \n"))
        XCTAssertEqual(text, "hello there")
    }

    func testNonEmptyPrimaryNeverResends() async throws {
        let calls = Counter()
        let text = try await run(primary: " hi ", resend: .failure(.offline), resendCalls: calls)
        XCTAssertEqual(text, "hi")
        XCTAssertEqual(calls.value, 0)
    }

    /// Below the half-second F9a boundary we do not ask a second time.
    func testShortClipSkipsTheResend() async {
        let calls = Counter()
        do {
            _ = try await run(duration: 0.499, resend: .success("x"), resendCalls: calls)
            XCTFail("expected emptyTranscript")
        } catch {
            XCTAssertEqual(error as? TranscriptionError, .emptyTranscript)
        }
        XCTAssertEqual(calls.value, 0)
    }
}

/// The empty-answer re-send is for a cloud model's nondeterminism. A model on
/// this Mac gives the same answer to the same audio, so asking again only
/// doubles the wait before "no speech".
final class EngineSecondChanceTests: XCTestCase {

    private actor Calls {
        private(set) var count = 0
        func add() { count += 1 }
    }

    private struct SilentEngine: TranscriptionEngine {
        let modelID = "silent"
        let answersTheSameTwice: Bool
        let calls = Calls()

        func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
            await calls.add()
            return ""
        }
    }

    private func calls(answersTheSameTwice: Bool) async -> Int {
        let engine = SilentEngine(answersTheSameTwice: answersTheSameTwice)
        let service = EngineTranscriptionService(
            engine: engine
        )
        do {
            _ = try await service.transcribe(
                audioURL: URL(fileURLWithPath: "/dev/null"), durationSeconds: 3, context: DictationContext()
            )
            XCTFail("an empty answer is .emptyTranscript")
        } catch {
            XCTAssertEqual(error as? TranscriptionError, .emptyTranscript)
        }
        return await engine.calls.count
    }

    func testACloudEngineIsAskedAgainAboutAnEmptyAnswer() async {
        let count = await calls(answersTheSameTwice: false)
        XCTAssertEqual(count, 2)
    }

    func testAnOnDeviceEngineIsNotRunTwiceForTheSameNothing() async {
        let count = await calls(answersTheSameTwice: true)
        XCTAssertEqual(count, 1)
    }
}

/// Vocabulary fail-open and suppression: a strange screen-context token must
/// never suppress the user's Dictionary, and an empty Dictionary must never be
/// suppressed at all.
final class GeminiVocabularyFallbackTests: XCTestCase {
    private let store = DictionaryStore()

    override func setUp() {
        UserDefaults.standard.removeObject(forKey: "dictionaryEntries")
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "dictionaryEntries")
    }

    private actor Attempts {
        private(set) var seen: [[String]] = []
        func record(_ terms: [String]) { seen.append(terms) }
    }

    func testGeminiVocabularyBudgetDoesNotChangeOtherEngines() {
        store.save((0..<1_010).map { DictionaryEntry(term: "v\($0)") })
        XCTAssertEqual(store.geminiVocabulary().count, 1_000)
        XCTAssertEqual(store.sanitizedVocabulary().count, 100)
    }

    func testBadScreenTermRetriesDictionaryOnlyAndNeverSuppressesDictionary() async throws {
        store.add(term: "Kubernetes")
        let suppression = GeminiTranscriptionService.Suppression()
        let attempts = Attempts()
        let plan = GeminiTranscriptionService.vocabularyPlan(
            dictionary: store, screenTerms: ["bad<token>"], suppression: suppression
        )

        let text = try await GeminiTranscriptionService.sendWithVocabularyFallback(plan: plan, suppression: suppression) { terms in
            await attempts.record(terms)
            if terms.contains("bad<token>") {
                throw TranscriptionError.badRequest("bad token")
            }
            return "hello"
        }

        let seen = await attempts.seen
        XCTAssertEqual(text, "hello")
        XCTAssertEqual(seen, [["Kubernetes", "bad<token>"], ["Kubernetes"]])
        XCTAssertFalse(suppression.isBlocked(["Kubernetes"]), "dictionary succeeded and must stay enabled")

        let nextPlan = GeminiTranscriptionService.vocabularyPlan(
            dictionary: store, screenTerms: ["Spanner"], suppression: suppression
        )
        XCTAssertEqual(nextPlan.dictionary, ["Kubernetes"])
        XCTAssertEqual(nextPlan.combined, ["Kubernetes", "Spanner"])
    }

    func testBadDictionaryWithScreenTermsFallsBackToEmptyAndSuppressesUntilEdited() async throws {
        store.add(term: "weird<entry>")
        let suppression = GeminiTranscriptionService.Suppression()
        let attempts = Attempts()
        let plan = GeminiTranscriptionService.vocabularyPlan(
            dictionary: store, screenTerms: ["Spanner"], suppression: suppression
        )

        let text = try await GeminiTranscriptionService.sendWithVocabularyFallback(plan: plan, suppression: suppression) { terms in
            await attempts.record(terms)
            if !terms.isEmpty {
                throw TranscriptionError.badRequest("bad vocab")
            }
            return "hello"
        }

        let seen = await attempts.seen
        XCTAssertEqual(text, "hello")
        XCTAssertEqual(seen, [["weird<entry>", "Spanner"], ["weird<entry>"], []])
        XCTAssertTrue(suppression.isBlocked(["weird<entry>"]))

        let suppressedPlan = GeminiTranscriptionService.vocabularyPlan(
            dictionary: store, screenTerms: ["Other"], suppression: suppression
        )
        XCTAssertEqual(suppressedPlan, .init(dictionary: [], combined: []))

        store.add(term: "Edited")
        let afterEdit = GeminiTranscriptionService.vocabularyPlan(
            dictionary: store, screenTerms: ["Other"], suppression: suppression
        )
        XCTAssertEqual(afterEdit.dictionary, ["Edited", "weird<entry>"])
    }

    func testBadScreenTermWithEmptyDictionaryNeverSuppressesFutureScreenTerms() async throws {
        let suppression = GeminiTranscriptionService.Suppression()
        let attempts = Attempts()
        let plan = GeminiTranscriptionService.vocabularyPlan(
            dictionary: store, screenTerms: ["bad<token>"], suppression: suppression
        )

        let text = try await GeminiTranscriptionService.sendWithVocabularyFallback(plan: plan, suppression: suppression) { terms in
            await attempts.record(terms)
            if !terms.isEmpty {
                throw TranscriptionError.badRequest("bad token")
            }
            return "hello"
        }

        let seen = await attempts.seen
        XCTAssertEqual(text, "hello")
        XCTAssertEqual(seen, [["bad<token>"], []])
        XCTAssertFalse(suppression.isBlocked([]))

        let nextPlan = GeminiTranscriptionService.vocabularyPlan(
            dictionary: store, screenTerms: ["Spanner"], suppression: suppression
        )
        XCTAssertEqual(nextPlan.combined, ["Spanner"])
    }

    func testBadRequestOnEmptyVocabularyNeverSuppressesDictionary() async {
        store.add(term: "Kubernetes")
        let suppression = GeminiTranscriptionService.Suppression()
        let plan = GeminiTranscriptionService.vocabularyPlan(
            dictionary: store, screenTerms: [], suppression: suppression
        )

        do {
            _ = try await GeminiTranscriptionService.sendWithVocabularyFallback(plan: plan, suppression: suppression) { _ in
                throw TranscriptionError.badRequest("invalid API key")
            }
            XCTFail("expected badRequest")
        } catch {
            XCTAssertEqual(error as? TranscriptionError, .badRequest("invalid API key"))
        }
        XCTAssertFalse(suppression.isBlocked(["Kubernetes"]))
    }
}
