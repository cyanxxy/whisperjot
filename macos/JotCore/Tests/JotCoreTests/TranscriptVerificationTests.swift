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

import Combine
import XCTest
@testable import JotCore

final class TranscriptVerificationTests: XCTestCase {
    // Enumerate subsequences by deleting arbitrary positions. The oracle
    // never builds the implementation's dynamic-programming table.
    private struct Example {
        let terms: [String]
        let tokens: [TranscriptDiff.Token]
        let text: String
        let choices: Set<String>

        init(_ terms: [String]) {
            self.terms = terms
            text = terms.joined(separator: " ")
            tokens = TranscriptDiff.tokenize(text)
            var found = Set<String>()
            for mask in 0..<(1 << terms.count) {
                var kept = ""
                for (i, term) in terms.enumerated() where mask & (1 << i) != 0 && term != "!" {
                    kept += term
                }
                found.insert(kept)
            }
            choices = found
        }
    }

    func testMaximumOrderedAlignmentAndRunCoalescing() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["JOT_VERIFY"] != "1", "Run scripts/verify.sh for exhaustive alignment")
        var examples = [Example([])]
        for size in 1...5 {
            var next = [Example]()
            for example in examples where example.terms.count == size - 1 {
                for term in ["a", "b", "!"] {
                    next.append(Example(example.terms + [term]))
                }
            }
            examples += next
        }
        XCTAssertEqual(examples.count, 364)
        for said in examples {
            for target in examples {
                let maximum = said.choices.intersection(target.choices).map(\.count).max() ?? 0
                let flags = TranscriptDiff.matchFlags(said: said.tokens, kept: target.tokens)
                let selected = zip(said.terms, flags).filter { $0.1 }.map { $0.0 }.joined()
                guard flags.count == said.terms.count, selected.count == maximum, target.choices.contains(selected) else {
                    return XCTFail("Non-maximal alignment for \(said.text) to \(target.text)")
                }
                let runs = TranscriptDiff.segments(verbatim: said.text, cleaned: target.text)
                let output = runs.map(\.text).joined()
                let surviving = runs.filter { !$0.isCut }.map(\.text).joined().filter { $0 != " " }
                guard output.utf8.elementsEqual(said.text.utf8),
                      runs.allSatisfy({ !$0.text.isEmpty }),
                      zip(runs, runs.dropFirst()).allSatisfy({ $0.isCut != $1.isCut }),
                      maximum == 0 ? !runs.contains(where: \.isCut) : surviving == selected else {
                    return XCTFail("Unfaithful segments for \(said.text) to \(target.text)")
                }
            }
        }
    }

    func testCreditRulesKeepEverythingBeforeTheJoin() throws {
        let phrases = LocalTranscriptHygiene.creditPhrases
        XCTAssertEqual(phrases.count, 13)
        let short = ["Amara.org", "Transcription by CastingWords"]
        // Foundation trimmingCharacters(in:) removes matching characters
        // from both ends (Apple reference, checked 2026-12-26). Only the
        // trailing join separates the credit from the user's text.
        var faults = [String]()
        var cases = 0
        for credit in phrases {
            XCTAssertEqual(LocalTranscriptHygiene.strip(credit), "")
            XCTAssertEqual(LocalTranscriptHygiene.strip(credit + " today"), credit + " today")
            for previous in phrases {
                let line = previous + " " + credit
                XCTAssertEqual(LocalTranscriptHygiene.strip(line), short.contains(credit) ? line : previous)
            }
            for prefix in ["-17 degrees", "-3.5", "--version", "−17 degrees", "37 degrees", "Voilà.", "東京", "فردا"] {
                for join in [" ", ", ", "\n", " — "] {
                    for form in [credit, credit.uppercased()] {
                        cases += 1
                        let input = prefix + join + form
                        let expected = short.contains(credit) ? input : prefix
                        let actual = LocalTranscriptHygiene.strip(input)
                        if !actual.utf8.elementsEqual(expected.utf8) { faults.append("\(input) → \(actual)") }
                    }
                }
            }
        }
        XCTAssertEqual(cases, 832)
        XCTAssertTrue(faults.isEmpty, "\(faults.count) of \(cases) prefixes changed. \(faults.prefix(3))")
    }

    func testOriginalSpacingSurvivesAlignment() {
        var lost = 0
        for start in ["", " ", "\t", "\n", "\u{a0}"] {
            for gap in [" ", "   ", "\t", "\n", "\u{a0}"] {
                for end in ["", " ", "\t", "\n", "\u{a0}"] {
                    let text = start + "one" + gap + "two" + end
                    let runs = TranscriptDiff.segments(verbatim: text, cleaned: "two")
                    if !runs.map(\.text).joined().utf8.elementsEqual(text.utf8) { lost += 1 }
                }
            }
        }
        XCTAssertEqual(lost, 0, "Original whitespace was lost before the first kept or cut word")
    }
}

private struct ScriptedLocal: TranscriptionEngine {
    let modelID = "fixture"
    let answersTheSameTwice = true
    let response: String

    func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        try await LocalEngine.run(errorPrefix: "test", artifactLabel: "test", deadline: deadline) {
            EngineTranscript(text: response)
        }.text
    }
}

private final class Preview: LiveTranscribing {
    let partials: AsyncStream<String>
    private let final: String
    private let recorder: LiveOutcomeRecorder
    private let local: Bool

    init(said: String, final: String, local: Bool, stats: LiveStats) {
        partials = AsyncStream { continuation in
            continuation.yield(said)
            continuation.finish()
        }
        self.final = final
        self.local = local
        recorder = LiveOutcomeRecorder(stats: stats)
    }

    func begin() async throws {}
    func enqueue(_ pcm: Data) {}
    func abort() async {}
    func finish(deadline: TimeInterval, framesWritten: Int64) async -> TranscriptionResult? {
        recorder.finalize(text: final, acceptedBytes: 32_000, framesWritten: framesWritten,
                          modelID: "test", source: "fixture", stripArtifacts: local, replacementRules: { [] })
    }
}

@MainActor
final class TextPipelineVerificationTests: RetryFixture {
    func testBatchAndLiveRetainTheSignInHistoryAndAtTheCursor() async throws {
        let defaults = UserDefaults.standard
        let entries = defaults.object(forKey: "dictionaryEntries")
        let languages = defaults.object(forKey: "spokenLanguages")
        defer {
            defaults.set(entries, forKey: "dictionaryEntries")
            defaults.set(languages, forKey: "spokenLanguages")
        }
        defaults.removeObject(forKey: "dictionaryEntries")
        defaults.removeObject(forKey: "spokenLanguages")
        for live in [false, true] {
            for prefix in ["-17 degrees", "17 degrees", "−17 degrees"] {
                let result = try await replay(said: prefix, final: prefix + ". Subtitles by Amara.org", live: live, local: true)
                XCTAssertEqual(result.words, prefix + ".", "Local path live=\(live)")
            }
        }
    }

    func testQueuedCorrectionSurvivesImmediateSessionTeardown() async throws {
        let result = try await replay(said: "um can you send it", final: "Can you send it?", live: true, local: false)
        XCTAssertEqual(result.shown, "Can you send it?")
    }

    func testAnimatedAmountsAndSymbolsAgreeWithInsertedWords() async throws {
        let changes = [("50", "$ 50"), ("50", "- 50"), ("50", "50 %"), ("50", "50 €"),
                       ("50", "50 🪙"), ("C++", "C#"), ("A+B", "AB"), ("1.50", "150"),
                       ("$50", "€50"), ("50", "-50"), ("50", "50%"), ("cat", "dog")]
        for (old, new) in changes {
            let final = "use " + new
            let result = try await replay(said: "um use " + old, final: final, live: true, local: false)
            XCTAssertEqual(result.words, final)
            if let shown = result.shown {
                XCTAssertEqual(shown, final, "The preview and accessibility label should match the inserted value")
            }
        }
        for item in ["50", "$50", "1.50", "cat"] {
            let result = try await replay(said: "um use " + item, final: "use " + item, live: true, local: false)
            XCTAssertEqual(result.shown, result.words)
        }
    }

    private func replay(said: String, final: String, live: Bool, local: Bool) async throws -> (words: String, shown: String?) {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preview = Preview(said: said, final: final, local: local, stats: LiveStats(defaults: defaults))
        let batch = EngineTranscriptionService(engine: ScriptedLocal(response: final))
        let capture = DictationCoordinatorTests.FakeCapture()
        let inserter = DictationCoordinatorTests.FakeInserter()
        let coordinator = DictationCoordinator(
            audioFactory: { capture }, transcription: batch, insertion: inserter,
            noiseHandlingEnabled: { false }, currentProvider: { local ? .parakeet : .gemini },
            couldHaveBeenSaid: { _ in true }, secureInputActive: { false },
            makeLiveSession: { _, _ in live ? preview : nil }
        )
        let db = try XCTUnwrap(store)
        coordinator.onSessionUpdate = { db.upsert(meta: $0, folder: $1) }
        // Use the HUD's scheduler. A synchronous insertion can finish and
        // clear the session before the subscriber gets its first turn.
        var edits: [TranscriptDiff.Correction] = []
        let subscription = coordinator.$liveCorrection
            .receive(on: DispatchQueue.main)
            .sink { if let edit = $0 { edits.append(edit) } }
        defer { subscription.cancel() }
        let deadline = Date().addingTimeInterval(4)
        XCTAssertTrue(coordinator.handle(.begin))
        while (!capture.started || (live && coordinator.partialTranscript != said)) && Date() < deadline {
            await Task.yield()
        }
        XCTAssertTrue(capture.started)
        if live { XCTAssertEqual(coordinator.partialTranscript, said) }
        let folder = try XCTUnwrap(coordinator.activeSessionFolder)
        try Data(repeating: 1, count: 32_000).write(to: FileLayout.audioCAF(in: folder))
        coordinator.handle(.finalize)
        while !coordinator.state.isTerminal && Date() < deadline { await Task.yield() }
        XCTAssertEqual(coordinator.state, .done(.inserted))
        let words = try XCTUnwrap(inserter.insertedText)
        db.reindex()
        let saved = try XCTUnwrap(db.records().first)
        XCTAssertEqual(saved.rawTranscript, words)
        XCTAssertEqual(saved.cleanedTranscript, words)
        XCTAssertEqual(coordinator.lastResult, words)
        XCTAssertTrue(db.deleteAll(removeFolders: true))
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        XCTAssertNil(coordinator.liveCorrection)
        XCTAssertEqual(edits.map(\.text), live ? [words] : [])
        let shown = edits.first.flatMap { edit in
            edit.segments.isEmpty ? nil : edit.segments.filter { !$0.isCut }.map(\.text).joined()
        }
        return (words, shown)
    }
}
