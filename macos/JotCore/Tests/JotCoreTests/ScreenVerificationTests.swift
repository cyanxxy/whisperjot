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

@MainActor
final class ScreenVerificationTests: RetryFixture {
    private func waitFor(_ condition: () -> Bool) async throws {
        let until = Date().addingTimeInterval(3)
        while !condition() {
            if Date() >= until { throw WaitFailure.deadline }
            await Task.yield()
        }
    }

    private enum WaitFailure: Error { case deadline }

    func testEveryThreeSessionSchedule() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let schedules = try XCTUnwrap(ProcessInfo.processInfo.environment["JOT_SCREEN_CASES"]).split(separator: " ")
        XCTAssertEqual(Set(schedules).count, 80)
        for events in schedules { try await replay(events, waitForLive: false) }
    }

    func testGraceTimeoutDoesNotCancelBatchHints() async throws {
        try await replay("A-aB+bCc!", waitForLive: true)
    }

    private func replay(_ events: Substring, waitForLive: Bool) async throws {
        let gates = (0..<3).map { _ in BoundedResult<[String]>() }
        var getters: [@Sendable () async -> [String]] = []
        let capture = (0..<3).map { _ in DictationCoordinatorTests.FakeCapture() }
        var current = 0
        let box = DictationCoordinatorTests.ContextBox()
        var service = DictationCoordinatorTests.FakeTranscription()
        service.seenContext = box
        let coordinator = DictationCoordinator(
            audioFactory: { capture[current] }, transcription: service, insertion: DictationCoordinatorTests.FakeInserter(),
            contextProvider: { DictationContext(targetAppName: String(current)) },
            noiseHandlingEnabled: { false }, currentProvider: { .gemini }, secureInputActive: { false },
            makeLiveSession: { _, fetch in getters.append(fetch); return nil },
            screenTerms: { context in
                guard let name = context.targetAppName, let index = Int(name) else { return [] }
                return await gates[index].wait()
            }
        )
        var expected: [String] = []
        var sent = false
        for event in events {
            switch event {
            case "A", "B", "C":
                current = try XCTUnwrap(["A", "B", "C"].firstIndex(of: event))
                XCTAssertTrue(coordinator.handle(.begin))
                try await waitFor { capture[current].started }
                XCTAssertEqual(getters.count, current + 1)
                if waitForLive && current == 2 {
                    let beforeAnswer = await getters[current]()
                    XCTAssertTrue(beforeAnswer.isEmpty)
                }
            case "-", "+":
                coordinator.handle(.cancel)
                XCTAssertEqual(coordinator.state, .cancelled)
            case "!":
                coordinator.handle(.finalize)
                try await waitFor { coordinator.state.isTerminal }
                XCTAssertEqual(coordinator.state, .done(.inserted), String(events))
                sent = true
            default:
                let index = try XCTUnwrap(["a", "b", "c"].firstIndex(of: event))
                let terms = ["Window\(index)"]
                if index == 2 && !sent { expected = terms }
                await gates[index].resolve(terms)
                // Wait for that exact reader to publish, including when its
                // session has already been cancelled or superseded.
                let received = await getters[index]()
                XCTAssertEqual(received, terms, String(events))
            }
        }
        XCTAssertEqual(box.value?.screenTerms, expected, String(events))
        XCTAssertEqual(box.value?.targetAppName, "2", String(events))
        await coordinator.prepareForTermination()
    }

    func testCandidateOrderAndLexiconSelection() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let learner = EditLearner(isOrdinaryWord: { ["file", "codekit"].contains($0) })
        let alphabet = ["sable", "Sable", "nori", "CodeKit", "File"]
        var tested = 0
        func visit(_ words: [String]) {
            let text = words.joined(separator: " ")
            let keys = words.map { $0.lowercased() }
            // Independent oracle, grouping all positions before ranking.
            var entries: [(term: String, score: Int, last: Int)] = []
            for key in Set(keys) {
                let indices = keys.indices.filter { keys[$0] == key }
                guard let last = indices.last else { continue }
                let preferred = indices.map { words[$0] }.first { $0 != key }
                if preferred != nil || indices.count >= 2 {
                    entries.append((preferred ?? key, indices.count + (preferred == nil ? 0 : 2), last))
                }
            }
            entries.sort { ($0.score, $0.last) > ($1.score, $1.last) }
            for excluded: Set<String> in [[], ["sable", "codekit"]] {
                let ranked = entries.map(\.term).filter { !excluded.contains($0.lowercased()) }
                let accepted = ranked.filter { $0 != "File" }
                XCTAssertEqual(ScreenVocabulary.rankedCandidates(in: text, excluding: excluded), ranked, text)
                XCTAssertEqual(ScreenVocabulary.terms(in: text, excluding: excluded, limit: 2, learner: learner),
                               Array(accepted.prefix(2)), text)
                tested += 1
            }
            if words.count < 5 { for word in alphabet { visit(words + [word]) } }
        }
        visit([])
        XCTAssertEqual(tested, 7812)
    }

    func testCandidateAndOutputCaps() {
        let names = (0..<224).map { i in
            "Term" + String(UnicodeScalar(97 + i / 26)!) + String(UnicodeScalar(97 + i % 26)!)
        }
        let learner = EditLearner()
        for count in [0, 1, 15, 16, 17, 29, 30, 31, 32, 199, 200, 201, 224] {
            let words = names.prefix(count)
            let text = words.joined(separator: " ")
            XCTAssertEqual(ScreenVocabulary.rankedCandidates(in: text), Array(words.reversed().prefix(200)))
            XCTAssertEqual(ScreenVocabulary.terms(in: text, learner: learner), Array(words.reversed().prefix(30)))
        }
    }

    func testStarredTermsKeepTheirSlotsAndPriorityAtTheByteBoundary() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "dictionaryEntries")
        defer { defaults.set(previous, forKey: "dictionaryEntries") }
        let store = DictionaryStore()
        let own = (0..<105).map { String(format: "D%03d", $0) }
        let extra = (0..<30).map { String(format: "É%02d", $0) }
        for count in [0, 69, 70, 71, 99, 100, 105] {
            for starred in Set([0, min(70, count), min(71, count), count]) {
                let entries = own.prefix(count).enumerated().map { index, term in
                    var entry = DictionaryEntry(term: term, starred: index < starred)
                    entry.createdAt = Date(timeIntervalSinceReferenceDate: Double(200 - index))
                    return entry
                }
                store.save(Array(entries.reversed()))
                for hints in [0, 1, 29, 30] {
                    let expected = Array((Array(own.prefix(starred)) + extra.prefix(hints) + own.dropFirst(starred).prefix(count - starred)).prefix(100))
                    let ordered = expected.filter { $0.hasPrefix("D") } + expected.filter { !$0.hasPrefix("D") }
                    for budget in [0, 4, 5, 349, 350, 351, 499, 500, 2048] {
                        let actual = store.sanitizedVocabulary(adding: Array(extra.prefix(hints)), maxBytes: budget)
                        XCTAssertEqual(actual, Array(ordered.prefix(budget / 5)))
                    }
                }
            }
        }
    }
}
