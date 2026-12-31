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
final class LearningVerificationTests: XCTestCase {
    func testEveryNoticeMergeKeepsOrderAndLatestPayload() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipIf(env["JOT_VERIFY"] != "1", "Run scripts/verify.sh for the merge table")
        let cases = try XCTUnwrap(env["JOT_NOTICE_CASES"]).split(separator: "\n")
        XCTAssertEqual(cases.count, 1_681)
        let entries = [DictionaryEntry(term: "one"), DictionaryEntry(term: "two")]
        func notice(_ token: Substring, starred: Bool) -> EditLearningCoordinator.Learned {
            let digits = token.compactMap(\.wholeNumberValue)
            let rows = digits.map { digit in
                var row = entries[digit / 4]
                row.starred = starred
                return row
            }
            func changed(_ bit: Int) -> Set<UUID> {
                Set(digits.filter { $0 & bit != 0 }.map { entries[$0 / 4].id })
            }
            return .init(entries: rows, casingTurnedOn: changed(1), misspellingAdded: changed(2))
        }
        for line in cases {
            let parts = line.split(separator: " ")
            guard parts.count == 3 else { return XCTFail("Invalid merge \(line)") }
            let older = notice(parts[0], starred: false)
            let newer = notice(parts[1], starred: true)
            let expected = notice(parts[2], starred: false)
            let merged = older.merging(newer)
            XCTAssertEqual(merged.entries.map(\.id), expected.entries.map(\.id), String(line))
            XCTAssertEqual(merged.casingTurnedOn, expected.casingTurnedOn, String(line))
            XCTAssertEqual(merged.misspellingAdded, expected.misspellingAdded, String(line))
            for entry in merged.entries {
                XCTAssertEqual(entry.starred, newer.entries.contains { $0.id == entry.id }, String(line))
            }
        }
    }

    // Foundation UserDefaults.init(suiteName:) and removePersistentDomain
    // (checked 2026-12-26). Reopen the private suite after every observation.
    func testEveryEvidenceTransitionSurvivesReopening() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipIf(env["JOT_VERIFY"] != "1", "Run scripts/verify.sh for generated learning histories")
        let traces = try XCTUnwrap(env["JOT_LEARNING_CASES"]).split(separator: "\n")
        XCTAssertEqual(traces.count, 150)
        for trace in traces { try replay(trace) }
    }

    private func replay(_ trace: Substring) throws {
        let parts = trace.split(separator: " ")
        guard parts.count == 2, parts[0].count == parts[1].count else { return XCTFail("Invalid trace \(trace)") }
        let name = "learning-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        func reopen() throws -> LearningStore {
            LearningStore(defaults: try XCTUnwrap(UserDefaults(suiteName: name)))
        }
        let spelling = LearnedCorrection(wrong: "Mansur", right: "Mansour", kind: .spelling)
        var now = Date(timeIntervalSince1970: 1_780_000_000)
        for (event, expected) in zip(parts[0], parts[1]) {
            let store = try reopen()
            var input = spelling
            var result: [LearnedCorrection] = []
            switch event {
            case "X", "x", "Y", "C":
                if event == "x" { input.wrong = "mansur" }
                if event == "Y" { input.right = "MANSOUR" }
                if event == "C" { input = .init(wrong: "mansour", right: "Mansour", kind: .casing) }
                result = store.record([input], now: now)
            case "E": result = store.recordExplicit([input])
            case "D": store.decline(term: "MANSOUR")
            case "A": store.allow(term: "mansour")
            case "R": store.reset()
            case "N", "O": now.addTimeInterval((event == "N" ? 30 : 31) * 86_400)
            default: return XCTFail("Unknown event \(event)")
            }
            let mask = try XCTUnwrap(expected.hexDigitValue)
            let saved = try reopen().load()
            XCTAssertEqual(result, mask & 8 == 0 ? [] : [input], String(trace))
            XCTAssertEqual(saved.declined, mask & 4 == 0 ? [] : ["mansour"], String(trace))
            let pending = ["Mansour", "MANSOUR"].enumerated().compactMap { i, word in
                mask & (1 << i) == 0 ? nil : word
            }
            XCTAssertEqual(saved.pending.map(\.correction.right).sorted(), pending.sorted(), String(trace))
            XCTAssertTrue(saved.pending.allSatisfy { $0.count == 1 && $0.correction.kind == .spelling }, String(trace))
        }
    }

    func testUndoWithoutLaterEdits() throws {
        try checkUndo(laterEdits: false)
    }

    func testUndoPreservesNewerManualChoices() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["JOT_VERIFY"] != "1", "Run scripts/verify.sh for stale Undo")
        try checkUndo(laterEdits: true)
    }

    // Canonically equivalent strings compare equal in Swift. Check on-disk
    // identity as well as equality before handing the terms to the learner.
    func testCanonicalSpellingsShareOneDictionaryEntryAndOneDecline() throws {
        let name = "unicode-\(UUID().uuidString)"
        let original = UserDefaults.standard.object(forKey: "dictionaryEntries")
        defer {
            UserDefaults.standard.set(original, forKey: "dictionaryEntries")
            UserDefaults.standard.removePersistentDomain(forName: name)
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let evidence = LearningStore(defaults: defaults)
        let dictionary = DictionaryStore()
        for word in ["Café", "Åland", "Jalapeño", "آباد", "한글"] {
            let decomposed = word.decomposedStringWithCanonicalMapping
            XCTAssertFalse(word.utf8.elementsEqual(decomposed.utf8))
            for (stored, alternate) in [(word, decomposed), (decomposed, word)] {
                evidence.reset()
                dictionary.save([])
                XCTAssertTrue(dictionary.add(term: stored))
                XCTAssertFalse(dictionary.add(term: alternate), word)
                XCTAssertEqual(DictionaryStore().entries().count, 1)
                evidence.decline(term: stored)
                let reopened = LearningStore(defaults: defaults)
                let fix = LearnedCorrection(wrong: "heard", right: alternate, kind: .spelling)
                XCTAssertTrue(reopened.recordExplicit([fix]).isEmpty, word)
                if word == "Café" {
                    dictionary.save([])
                    let coordinator = EditLearningCoordinator(reader: AXReadBack(), evidence: reopened,
                                                               dictionary: dictionary, isEnabled: { true })
                    let corrected = "meet at \(alternate) today"
                    XCTAssertNil(coordinator.learnFromFix(original: "meet at Cafe today", corrected: corrected))
                    XCTAssertTrue(dictionary.entries().isEmpty)
                    reopened.allow(term: stored)
                    XCTAssertNotNil(coordinator.learnFromFix(original: "meet at Cafe today", corrected: corrected))
                    reopened.decline(term: stored)
                }
                reopened.allow(term: alternate)
                XCTAssertFalse(reopened.load().isDeclined(stored))
            }
        }
    }

    func testReadbackTracksUTF16RangesAndRejectsChangedContext() throws {
        let endings = ["", "\n", "\r", "\r\n", "\n" + String(repeating: " ", count: 16)]
        for gap in 0...22 {
            for symbol in ["🙂", "👩‍💻", "e\u{301}", "آ", "한"] {
                let prefix = "before " + symbol + String(repeating: " ", count: gap)
                for ending in endings {
                    let typed = "I don't use -- kubernetes..."
                    let actual = "I don’t use — kubernetes…"
                    let matched = try XCTUnwrap(AXReadBack.matchInserted(
                        inserted: typed, in: prefix + actual + ending, windowStart: 7
                    ))
                    let observation = InsertionObservation(
                        pid: 1, bundleID: nil, element: nil, inserted: matched.inserted,
                        location: matched.location, contextBefore: matched.contextBefore
                    )
                    let range = observation.readRange()
                    XCTAssertEqual(matched.location, 7 + prefix.utf16.count)
                    XCTAssertEqual(matched.inserted, actual)
                    XCTAssertLessThanOrEqual(matched.contextBefore.utf16.count, 20)
                    XCTAssertFalse(matched.contextBefore.contains("\u{FFFD}"))
                    XCTAssertTrue(prefix.utf16.suffix(matched.contextBefore.utf16.count)
                        .elementsEqual(matched.contextBefore.utf16))
                    XCTAssertEqual(range.location, matched.location - matched.contextBefore.utf16.count)
                    XCTAssertEqual(NSMaxRange(range), matched.location + actual.utf16.count + 20)
                    let fixed = actual.replacingOccurrences(of: "kubernetes", with: "Kubernetes")
                    for changed in [false, true] {
                        let context = changed ? "!" + matched.contextBefore : matched.contextBefore
                        let found = EditLearner().corrections(inserted: matched.inserted,
                            contextBefore: matched.contextBefore, window: context + fixed, windowIsClipped: false)
                        XCTAssertEqual(found, changed ? [] : [
                            LearnedCorrection(wrong: "kubernetes", right: "Kubernetes", kind: .casing)
                        ])
                    }
                }
            }
        }
    }

    private func checkUndo(laterEdits: Bool) throws {
        let name = "undo-\(UUID().uuidString)"
        let original = UserDefaults.standard.object(forKey: "dictionaryEntries")
        defer {
            UserDefaults.standard.set(original, forKey: "dictionaryEntries")
            UserDefaults.standard.removePersistentDomain(forName: name)
        }
        let evidence = LearningStore(defaults: try XCTUnwrap(UserDefaults(suiteName: name)))
        let dictionary = DictionaryStore()
        let coordinator = EditLearningCoordinator(reader: AXReadBack(), evidence: evidence,
                                                   dictionary: dictionary, isEnabled: { true })
        for source in [DictionaryEntry.Source.manual, .csv] {
            for order in ["S", "C", "SC", "CS"] {
                evidence.reset()
                let entry = DictionaryEntry(term: "Kubernetes", starred: true, source: source, enforceCasing: false)
                dictionary.save([entry])
                var notice: EditLearningCoordinator.Learned?
                for event in order {
                    let before = event == "S" ? "deploy cooper netties today" : "deploy kubernetes today"
                    let change = try XCTUnwrap(coordinator.learnFromFix(original: before, corrected: "deploy Kubernetes today"))
                    notice = notice?.merging(change) ?? change
                }
                let learned = try XCTUnwrap(notice)
                XCTAssertEqual(learned.entries.map(\.id), [entry.id])
                XCTAssertEqual(learned.misspellingAdded.contains(entry.id), order.contains("S"))
                XCTAssertEqual(learned.casingTurnedOn.contains(entry.id), order.contains("C"))
                let replace = laterEdits && order.contains("S")
                let choose = laterEdits && order.contains("C")
                if replace {
                    XCTAssertTrue(dictionary.update(id: entry.id, term: entry.term, misspelling: "KubeAlias"))
                }
                if choose {
                    dictionary.toggleCasing(id: entry.id)
                    dictionary.toggleCasing(id: entry.id)
                }
                let beforeUndo = try XCTUnwrap(dictionary.entries().first)
                if replace {
                    XCTAssertEqual(beforeUndo.misspelling, "KubeAlias")
                    XCTAssertFalse(beforeUndo.misspellingIsLearned)
                }
                if choose { XCTAssertTrue(beforeUndo.enforcesCasing && beforeUndo.casingIsChosen) }
                coordinator.undo(learned)
                let saved = try XCTUnwrap(DictionaryStore().entries().first)
                let trace = "\(source), learned \(order), later edits=\(laterEdits)"
                XCTAssertEqual(saved.id, entry.id, trace)
                XCTAssertEqual(saved.source, source, trace)
                XCTAssertTrue(saved.starred, trace)
                XCTAssertEqual(saved.misspelling, replace ? "KubeAlias" : nil, trace)
                XCTAssertEqual(saved.enforcesCasing, choose, trace)
                XCTAssertTrue(evidence.load().isDeclined(entry.term), trace)
                let after = ReplacementEngine.apply(dictionary.replacementRules(), to: "KubeAlias kubernetes")
                XCTAssertEqual(after, (replace ? "Kubernetes" : "KubeAlias") + (choose ? " Kubernetes" : " kubernetes"), trace)
            }
        }
    }
}

// Hold the timed read at the service boundary while the next dictation
// asks for a final check of the same insertion. No Accessibility calls.
@MainActor
private final class OverlappingReader: EditReading {
    private let answers: [String]
    private let (gate, release) = AsyncStream<Void>.makeStream()
    private(set) var reads = 0
    private(set) var checkingFocus = false
    private(set) var overlap = false
    private var reading = false

    init(_ answers: [String]) { self.answers = answers }

    func capture(inserted: String, expectedPID: pid_t?, bundleID: String?) async -> Result<InsertionObservation, CaptureMiss> {
        .success(.init(pid: 1, bundleID: nil, element: nil, inserted: inserted, location: 0, contextBefore: ""))
    }

    func isFocused(_ observation: InsertionObservation) async -> Bool {
        checkingFocus = true
        return true
    }

    func resume() { release.finish() }

    func read(_ observation: InsertionObservation) async -> ObservedWindow? {
        if reading { overlap = true }
        reading = true
        defer { reading = false }
        let index = reads
        reads += 1
        if index == 0 { for await _ in gate { break } }
        guard index < answers.count else { return nil }
        return ObservedWindow(text: answers[index], isClipped: false)
    }
}

extension LearningVerificationTests {
    private func replayReads(
        _ before: String, _ first: String, _ second: String, evidence: LearningStore,
        afterFirstNotice: ((DictionaryEntry) -> Void)? = nil
    ) async throws -> [String] {
        let reader = OverlappingReader([first, second])
        let watcher = EditLearningCoordinator(
            reader: reader, evidence: evidence,
            timing: .init(captureAttempts: [0], check: 0, followUpWindow: 300), isEnabled: { true }
        )
        defer { reader.resume(); watcher.stop() }
        var notices: [String] = []
        watcher.onLearned = { result in
            notices.append(result.headline)
            if notices.count == 1, let entry = result.entries.first { afterFirstNotice?(entry) }
        }
        let deadline = ContinuousClock.now + .seconds(3)
        func wait(_ ready: () -> Bool) async throws {
            while !ready() {
                guard ContinuousClock.now < deadline else {
                    XCTFail("No progress with reads \(first), \(second)")
                    throw CancellationError()
                }
                await Task.yield()
            }
        }
        watcher.didInsert(before, targetPID: 1, bundleID: nil)
        try await wait { reader.reads == 1 }
        if afterFirstNotice != nil {
            reader.resume()
            try await wait { !notices.isEmpty }
        }
        watcher.dictationWillBegin()
        try await wait { reader.checkingFocus }
        reader.resume()
        try await wait { !watcher.isWatching }
        XCTAssertEqual(reader.reads, 2)
        XCTAssertFalse(reader.overlap)
        return notices
    }

    func testWatcherCreditsFoldedKeysOnceAcrossBothReads() async throws {
        let suite = "watch-folded-\(UUID().uuidString)"
        let original = UserDefaults.standard.object(forKey: "dictionaryEntries")
        defer {
            UserDefaults.standard.set(original, forKey: "dictionaryEntries")
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let evidence = LearningStore(defaults: defaults)
        let dictionary = DictionaryStore()
        for (left, right) in [("mansur", "Mansur"), ("Mansur", "mansur")] {
            func field(_ edits: Int) -> String {
                "call \(edits & 1 == 0 ? left : "Mansour") then \(edits & 2 == 0 ? right : "Mansour") tomorrow"
            }
            for first in 0..<4 {
                for second in 0..<4 {
                    evidence.reset()
                    dictionary.save([])
                    let observed = try await replayReads(field(0), field(first), field(second), evidence: evidence)
                    let prior = first | second != 0
                    XCTAssertEqual(evidence.load().pending.map(\.count), prior ? [1] : [])
                    XCTAssertTrue(dictionary.entries().isEmpty)
                    XCTAssertTrue(observed.isEmpty)
                    let notices = try await replayReads(field(0), field(3), field(3), evidence: evidence)
                    XCTAssertEqual(notices, prior ? ["Mansour"] : [])
                    XCTAssertEqual(dictionary.entries().map(\.term), notices)
                    XCTAssertEqual(evidence.load().pending.map(\.count), prior ? [] : [1])
                }
            }
            dictionary.save([])
            evidence.decline(term: "Mansour")
            let notices = try await replayReads(field(0), field(2), field(3), evidence: evidence)
            XCTAssertTrue(evidence.load().pending.isEmpty)
            XCTAssertTrue(dictionary.entries().isEmpty)
            XCTAssertTrue(notices.isEmpty)
        }
        let notices = try await replayReads(
            "use kubernetes and KUBERNETES today", "use kubernetes and Kubernetes today",
            "use Kubernetes and Kubernetes today", evidence: evidence
        ) { dictionary.toggleCasing(id: $0.id) }
        XCTAssertEqual(notices, ["Kubernetes"])
        XCTAssertEqual(dictionary.entries().first?.enforcesCasing, false)
    }

    func testWatcherIdentityKeepsExistingEvidenceAndExplicitFixes() throws {
        let suite = "watch-reopen-\(UUID().uuidString)"
        let original = UserDefaults.standard.object(forKey: "dictionaryEntries")
        defer {
            UserDefaults.standard.set(original, forKey: "dictionaryEntries")
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let old = #"{"pending":[{"correction":{"wrong":"mansur","right":"Mansour","kind":"spelling"},"count":1,"lastSeen":0}],"declined":["blocked"]}"#
        defaults.set(Data(old.utf8), forKey: "learningEvidence")
        let evidence = LearningStore(defaults: defaults)
        let loaded = evidence.load()
        XCTAssertEqual(loaded.pending.map(\.count), [1])
        XCTAssertTrue(loaded.isDeclined("Blocked"))
        evidence.save(loaded)
        XCTAssertEqual(LearningStore(defaults: defaults).load(), loaded)
        DictionaryStore().save([])
        let watcher = EditLearningCoordinator(reader: OverlappingReader([]), evidence: evidence, isEnabled: { true })
        let fixed = watcher.learnFromFix(original: "call Mansur tomorrow", corrected: "call Mansour tomorrow")
        XCTAssertEqual(fixed?.headline, "Mansour")
        XCTAssertTrue(evidence.load().pending.isEmpty)
    }

    func testOneInsertionCountsOnceAcrossOverlappingChecks() async throws {
        let suite = "watch-\(UUID().uuidString)"
        let original = UserDefaults.standard.object(forKey: "dictionaryEntries")
        defer {
            UserDefaults.standard.set(original, forKey: "dictionaryEntries")
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let evidence = LearningStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let dictionary = DictionaryStore()
        func field(_ flags: Int) -> String {
            let name = flags & 1 == 0 ? "Mansur" : "Mansour"
            let term = flags & 2 == 0 ? "kubernetes" : "Kubernetes"
            return "ask \(name) about \(term) today"
        }
        for first in 0..<4 {
            for second in 0..<4 {
                evidence.reset()
                dictionary.save([])
                _ = try await replayReads(field(0), field(first), field(second), evidence: evidence)
                let flags = first | second
                XCTAssertEqual(dictionary.entries().map(\.term), flags & 2 == 0 ? [] : ["Kubernetes"])
                XCTAssertEqual(evidence.load().pending.map(\.correction.right), flags & 1 == 0 ? [] : ["Mansour"])
            }
        }
    }
}
