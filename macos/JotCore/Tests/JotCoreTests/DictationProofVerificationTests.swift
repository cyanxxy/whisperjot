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

struct DictationProofCases: Decodable {
    struct Entry: Decodable {
        let term, source: String
        let learned, star, casing: Bool
    }
    struct Collision: Decodable {
        let rows: [Entry]
        let expected: [String]
    }
    struct Phrase: Decodable {
        let rules: [[[Int]]]
        let input, output: [Int]
    }
    struct Delivery: Decodable, Sendable {
        let stream, batch, gap, answer: String
        let useBatch, submit: Bool
        let warning: String?
    }
    struct Vocabulary: Decodable {
        let terms, hints, expected: [String]
        let stars, budget: Int
    }
    struct Slots: Decodable {
        let cap, count, stars, hints, own, extra: Int
    }
    let vocabulary: [Vocabulary]
    let slots: [Slots]
    let batch: [String]
    let dictionary: [Collision]
    let phrases: [Phrase]
    let delivery: [Delivery]

    static func load() throws -> Self {
        let path = ProcessInfo.processInfo.environment["JOT_DICTATION_PROOFS"]
        try XCTSkipIf(path == nil, "Run scripts/verify-dictation.sh for the Lean fixtures")
        let data = try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(path)))
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

@MainActor
final class DictationProofVerificationTests: RetryFixture {
    func testVocabularyBudgets() throws {
        let cases = try DictationProofCases.load()
        let dictionary = DictionaryStore()
        let saved = UserDefaults.standard.object(forKey: "dictionaryEntries")
        defer { UserDefaults.standard.set(saved, forKey: "dictionaryEntries") }

        var previous: [String] = []
        var previousStars = -1
        func install(_ terms: [String], starred: Int) {
            guard previousStars != starred || previous != terms else { return }
            previous = terms
            previousStars = starred
            let entries = terms.enumerated().map { index, term in
                var entry = DictionaryEntry(term: term, starred: index < starred)
                entry.createdAt = Date(timeIntervalSinceReferenceDate: Double(-index))
                return entry
            }
            dictionary.save(Array(entries.reversed()))
        }

        XCTAssertEqual(cases.vocabulary.count, 708)
        for row in cases.vocabulary {
            install(row.terms, starred: row.stars)
            XCTAssertEqual(dictionary.sanitizedVocabulary(adding: row.hints, maxBytes: row.budget),
                           row.expected, "\(row)")
        }

        XCTAssertEqual(cases.slots.count, 128)
        let terms = (0..<1005).map { "D\($0)" }
        let hints = (0..<30).map { "H\($0)" }
        for row in cases.slots {
            install(Array(terms.prefix(row.count)), starred: row.stars)
            let extra = Array(hints.prefix(row.hints))
            let actual = row.cap == 1000 ? dictionary.geminiVocabulary(adding: extra)
                : dictionary.sanitizedVocabulary(adding: extra)
            XCTAssertEqual(actual, Array(terms.prefix(row.own) + hints.prefix(row.extra)), "\(row)")
        }
    }

    func testPriorityAndSinglePass() throws {
        let cases = try DictationProofCases.load()
        let dictionary = DictionaryStore()
        let saved = UserDefaults.standard.object(forKey: "dictionaryEntries")
        defer { UserDefaults.standard.set(saved, forKey: "dictionaryEntries") }
        XCTAssertEqual(cases.dictionary.count, 576)
        for test in cases.dictionary {
            let entries = try test.rows.enumerated().map { index, row in
                var entry = DictionaryEntry(
                    term: row.term, misspelling: index == 2 ? nil : (index == 0 ? "Echo" : "echo"),
                    starred: row.star, source: try XCTUnwrap(DictionaryEntry.Source(rawValue: row.source)),
                    enforceCasing: row.casing, misspellingIsLearned: row.learned
                )
                entry.createdAt = Date(timeIntervalSince1970: Double(index))
                return entry
            }
            dictionary.save(entries)
            let rules = dictionary.replacementRules()
            XCTAssertEqual(rules.map(\.right), test.expected, "\(test)")
            let winner = test.expected.first ?? "ECHO"
            XCTAssertEqual(ReplacementEngine.apply(rules, to: "ECHO, echoing"), "\(winner), echoing", "\(test)")
        }

        func text(_ tokens: [Int]) -> String {
            tokens.map { ["a", "b", "a_b"][$0] }.joined(separator: " ")
        }
        XCTAssertEqual(cases.phrases.count, 242)
        for row in cases.phrases {
            let rules = row.rules.map { ReplacementEngine.Rule(wrong: text($0[0]), right: text($0[1])) }
            XCTAssertEqual(ReplacementEngine.apply(rules, to: text(row.input)), text(row.output), "\(row)")
        }
    }

    private enum WaitFailure: Error { case deadline }

    // XCTest asynchronous tests (Apple, 2026-12-28). Yield the owner actor
    // until the observed step, with a deadline only to detect a stalled test.
    private func waitFor(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !ready() {
            if ContinuousClock.now >= deadline { throw WaitFailure.deadline }
            await Task.yield()
        }
    }

    func testLiveAndBatchDecisions() async throws {
        let cases = try DictationProofCases.load()
        let suite = "verification-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let saved = UserDefaults.standard.object(forKey: "dictionaryEntries")
        defer {
            UserDefaults.standard.set(saved, forKey: "dictionaryEntries")
            defaults.removePersistentDomain(forName: suite)
        }
        // A second correction pass would change the first replacement again.
        DictionaryStore().save([DictionaryEntry(term: "Bravo", misspelling: "alpha"),
                                DictionaryEntry(term: "Charlie", misspelling: "Bravo")])
        XCTAssertEqual(cases.delivery.count, 392)
        for row in cases.delivery {
            try await replay(row, stats: LiveStats(defaults: defaults))
        }
    }

    private func replay(_ row: DictationProofCases.Delivery, stats: LiveStats) async throws {
        let capture = DictationCoordinatorTests.FakeCapture()
        let insertion = DictationCoordinatorTests.FakeInserter()
        var inserted: [String] = []
        insertion.during = { [weak insertion] in inserted.append(insertion?.insertedText ?? "") }
        if row.gap != "none" { capture.result.gapMarkers = [row.gap == "middle" ? 0.5 : 0] }
        capture.result.lostOpeningAudio = row.gap == "opening"
        let endpoint = ScriptedTranscription { _ in
            switch row.batch {
            case "complete", "partial":
                return EngineTranscript(text: "batch alpha", isPartial: row.batch == "partial").result(modelID: "batch")
            case "offline": throw TranscriptionError.offline
            case "silence": throw TranscriptionError.noSpeech
            case "auth": throw TranscriptionError.auth
            case "modelAccess": throw TranscriptionError.modelUnavailable(model: "test", detail: nil)
            case "badRequest": throw TranscriptionError.badRequest("test")
            case "rateLimited": throw TranscriptionError.rateLimitedTransient
            case "quotaExhausted": throw TranscriptionError.rateLimitedDaily
            case "timeout": throw TranscriptionError.timeout
            case "localModel": throw TranscriptionError.localModel("test")
            case "validation": throw TranscriptionError.untranscribedSpeech
            case "network": throw TranscriptionError.network("test")
            case "safetyBlocked": throw TranscriptionError.safetyBlocked
            default: preconditionFailure("Unknown batch answer \(row.batch)")
            }
        }
        let live = ProofStream(row.stream, stats: stats)
        let c = DictationCoordinator(
            audioFactory: { capture }, transcription: endpoint, insertion: insertion,
            noiseHandlingEnabled: { false }, currentProvider: { .gemini },
            couldHaveBeenSaid: { _ in row.stream != "rejected" }, secureInputActive: { false },
            makeLiveSession: { _, _ in row.stream == "off" ? nil : live },
            shouldDiscardAsNoSpeech: { _ in row.stream == "noise" }
        )
        var warnings: [String] = []
        c.onWordsMissing = { warnings.append($0 == .modelStoppedEarly ? "model" : "mic") }
        XCTAssertTrue(c.handle(.begin))
        let folder = try XCTUnwrap(c.activeSessionFolder)
        try await waitFor { capture.started && (row.stream == "off" || c.partialTranscript == "speculative") }
        c.handle(.finalize)
        c.handle(.finalize)
        try await waitFor { c.state.isTerminal }
        let trace = String(describing: row)
        let meta = SessionMeta.read(from: folder)
        XCTAssertEqual(endpoint.callCount, row.useBatch ? 1 : 0, trace)
        let finishes = await live.finishes
        XCTAssertEqual(finishes, row.stream == "off" ? 0 : 1, trace)
        XCTAssertEqual(warnings, row.warning.map { [$0] } ?? [], trace)
        XCTAssertEqual(c.partialTranscript, "", trace)
        XCTAssertNil(c.liveCorrection, trace)
        let delivers = ["complete", "partial", "live"].contains(row.answer)
        let source = row.answer == "live" ? "live" : "batch"
        let clean = delivers ? "\(source) Bravo" : nil
        XCTAssertEqual(inserted, clean.map { [$0] } ?? [], trace)
        XCTAssertEqual(insertion.allowedSubmit, delivers ? row.submit : nil, trace)
        XCTAssertEqual(c.lastResult, clean, trace)
        XCTAssertEqual(meta?.rawTranscript, delivers ? "\(source) alpha" : nil, trace)
        XCTAssertEqual(meta?.cleanedTranscript, clean, trace)
        if delivers {
            XCTAssertEqual(c.state, .done(.inserted), trace)
            XCTAssertEqual(meta?.status, .inserted, trace)
            XCTAssertEqual(meta?.isPartial, row.answer == "partial", trace)
            XCTAssertEqual(meta?.modelID, source, trace)
        } else if row.answer == "silence" {
            XCTAssertEqual(c.state, .done(.silent), trace)
            if row.stream == "noise" {
                XCTAssertEqual(meta?.status, .failed, trace)
                XCTAssertEqual(meta?.errorCode, "no_speech", trace)
            } else {
                XCTAssertNil(meta, trace)
            }
        } else if row.answer == "offline" {
            XCTAssertEqual(c.state, .done(.queuedForRetry), trace)
            XCTAssertEqual(meta?.status, .queuedForRetry, trace)
            XCTAssertEqual(meta?.errorCode, "offline", trace)
        } else {
            XCTAssertEqual(SharedVectorSessionTests.name(of: c.state), "failed:\(row.answer)", trace)
            XCTAssertEqual(meta?.status, .failed, trace)
            if row.stream == "clear" { XCTAssertEqual(meta?.errorCode, "voiceEditCleared", trace) }
        }
    }
}

private actor ProofStream: LiveTranscribing {
    let kind: String
    let stats: LiveStats
    private(set) var finishes = 0
    nonisolated let partials = AsyncStream<String> { $0.yield("speculative"); $0.finish() }

    init(_ kind: String, stats: LiveStats) {
        self.kind = kind
        self.stats = stats
    }

    func begin() async throws {}
    nonisolated func enqueue(_ pcm: Data) {}
    func abort() async {}

    func finish(deadline: TimeInterval, framesWritten: Int64) async -> TranscriptionResult? {
        finishes += 1
        if kind == "clear" { return TranscriptionResult(rawTranscript: "", cleanedTranscript: "", modelID: "live") }
        return LiveOutcomeRecorder(stats: stats).finalize(
            text: kind == "missing" ? "" : "live alpha",
            acceptedBytes: framesWritten * 2 - (kind == "truncated" ? 2 : 0),
            framesWritten: framesWritten, modelID: "live", source: "fixture",
            replacementRules: { DictionaryStore().replacementRules() }
        )
    }
}

// A server may return normally even when its caller has already cancelled.
// Hold each reply independently so cancellation cannot select the order.
@MainActor
private final class PendingReplies: TranscriptionServicing {
    enum Answer: CaseIterable, Sendable { case complete, partial, auth }
    let gates = (0..<3).map { _ in BoundedResult<Answer>() }
    private(set) var started = 0
    private(set) var returned = Set<Int>()

    func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
        let index = started
        started += 1
        let answer = await gates[index].wait()
        returned.insert(index)
        if answer == .auth { throw TranscriptionError.auth }
        return TranscriptionResult(rawTranscript: "raw \(index)", cleanedTranscript: "clean \(index)",
                                   modelID: "test", isPartial: answer == .partial)
    }
}

extension DictationProofVerificationTests {
    func testRetiredRepliesAcrossTwoRestarts() async throws {
        for first in 0..<3 {
            for second in 0..<3 where first != second {
                for a in PendingReplies.Answer.allCases {
                    for b in PendingReplies.Answer.allCases {
                        try await restart(order: [first, second, 3 - first - second], answers: [a, b, .complete])
                    }
                }
            }
        }
    }

    private func restart(order: [Int], answers: [PendingReplies.Answer]) async throws {
        let replies = PendingReplies()
        let insertion = DictationCoordinatorTests.FakeInserter()
        var inserted: [String] = []
        insertion.during = { [weak insertion] in inserted.append(insertion?.insertedText ?? "") }
        let c = DictationCoordinator(
            audioFactory: {
                let capture = DictationCoordinatorTests.FakeCapture()
                capture.result = AudioCaptureResult(framesWritten: 192_000, durationSeconds: 12)
                return capture
            },
            transcription: replies, insertion: insertion, noiseHandlingEnabled: { false },
            currentProvider: { .gemini }, secureInputActive: { false }
        )
        let trace = "order=\(order) answers=\(answers)"
        c.onWordsMissing = { _ in XCTFail("Stale warning \(trace)") }
        var folders: [URL] = []
        for index in 0..<3 {
            XCTAssertTrue(c.handle(.begin), trace)
            folders.append(try XCTUnwrap(c.activeSessionFolder))
            try await waitFor { c.state == .recording(locked: false) }
            c.handle(.finalize)
            try await waitFor { replies.started > index }
            XCTAssertEqual(c.state, .transcribing, trace)
            if index < 2 {
                c.handle(.cancel)
                XCTAssertEqual(c.state, .cancelled, trace)
            }
        }
        for index in order {
            await replies.gates[index].resolve(answers[index])
            try await waitFor { replies.returned.contains(index) }
            if index == 2 { try await waitFor { c.state.isTerminal } }
            let finished = replies.returned.contains(2)
            XCTAssertEqual(c.state, finished ? .done(.inserted) : .transcribing, trace)
            XCTAssertEqual(c.activeSessionFolder, finished ? nil : folders[2], trace)
            XCTAssertEqual(inserted, finished ? ["clean 2"] : [], trace)
            XCTAssertEqual(insertion.allowedSubmit, finished ? true : nil, trace)
            XCTAssertEqual(c.lastResult, finished ? "clean 2" : nil, trace)
            let current = try XCTUnwrap(SessionMeta.read(from: folders[2]))
            XCTAssertEqual(current.status, finished ? .inserted : .recorded, trace)
            XCTAssertEqual(current.rawTranscript, finished ? "raw 2" : nil, trace)
            for folder in folders.prefix(2) {
                let retired = try XCTUnwrap(SessionMeta.read(from: folder))
                XCTAssertEqual(retired.status, .cancelled, trace)
                XCTAssertNil(retired.rawTranscript, trace)
            }
        }
    }
}
