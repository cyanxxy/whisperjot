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
final class EvidenceVerificationTests: XCTestCase {
    private struct Batch: Decodable {
        let name: String
        let ages: [Int]
        let request: [Int]
        let learned: [Int]
        let pending: [Int]
    }

    private func pair(_ id: Int) -> LearnedCorrection {
        LearnedCorrection(wrong: "wrong\(id)", right: "Term\(id)", kind: .spelling)
    }

    func testExpiryAndStableEvictionAtCapacity() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["JOT_VERIFY"] == "1")
        let path = try XCTUnwrap(env["JOT_EVIDENCE_CASES"])
        let rows = try JSONDecoder().decode([Batch].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        XCTAssertEqual(rows.count, 160)
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        for row in rows {
            var evidence = LearningEvidence()
            for (id, age) in row.ages.enumerated() {
                _ = evidence.bump(pair(id), now: now.addingTimeInterval(-Double(age) / 1000))
            }
            let learned = EditLearner.accumulate(row.request.map(pair), into: &evidence, now: now)
            XCTAssertEqual(learned, row.learned.map(pair), row.name)
            XCTAssertTrue(evidence.pending.map(\.correction) == row.pending.map(pair), row.name)
            XCTAssertTrue(evidence.pending.allSatisfy { $0.count == 1 && now.timeIntervalSince($0.lastSeen) <= 2_592_000 })
        }
    }

    func testRefreshingAndAllowingAtCapacity() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let suite = "renew-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        func reopen() throws -> LearningStore {
            LearningStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        }
        let base = Date(timeIntervalSince1970: 1_780_000_000)
        for refreshed in [0, 1, 100, 199] {
            var seed = LearningEvidence()
            for id in 0..<200 { seed.decline(term: pair(id).right) }
            let store = try reopen()
            store.save(seed)
            let key = pair(refreshed).right
            store.decline(term: key.uppercased())
            let recency = (0..<200).filter { $0 != refreshed } + [refreshed, 200]
            store.decline(term: pair(200).right)
            let recent = try reopen().load()
            XCTAssertEqual(recent.declined, recency.dropFirst().map { pair($0).right.lowercased() })
            XCTAssertTrue(recent.isDeclined(key))
            XCTAssertTrue(store.record([pair(refreshed), pair(999)], now: base).isEmpty)
            store.allow(term: key)
            XCTAssertFalse(try reopen().load().isDeclined(key))
            XCTAssertEqual(store.recordExplicit([pair(refreshed), pair(200)]), [pair(refreshed)])
            store.allowAll()
            XCTAssertTrue(try reopen().load().declined.isEmpty)
            XCTAssertEqual(try reopen().load().pending.map(\.correction), [pair(999)])
            store.reset()
            XCTAssertTrue(try reopen().load().pending.isEmpty)
        }
    }

    func testMonthBoundaryAcrossReopen() throws {
        let suite = "age-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        func reopen() throws -> LearningStore {
            LearningStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        }
        let base = Date(timeIntervalSince1970: 1_780_000_000)
        for millis in [0, 2_591_999_999, 2_592_000_000, 2_592_000_001, 2_678_400_000] {
            for variant in 0...2 {
                let store = try reopen()
                store.reset()
                let first = pair(0)
                XCTAssertEqual(store.record([first], now: base), [])
                var next = first
                if variant == 1 { next.wrong = next.wrong.uppercased() }
                if variant == 2 { next.right = next.right.uppercased() }
                let heard = try reopen().record([next], now: base.addingTimeInterval(Double(millis) / 1000))
                let expired = millis > 2_592_000_000
                let repeatKey = variant != 2
                XCTAssertEqual(heard, repeatKey && !expired ? [next] : [])
                let remaining = try reopen().load().pending.map(\.correction)
                XCTAssertEqual(remaining, expired ? [next] : repeatKey ? [] : [first, next])
            }
        }
    }

    @MainActor
    private final class Field: EditReading {
        let after: String
        init(_ text: String) { after = text }
        func capture(inserted: String, expectedPID: pid_t?, bundleID: String?) async -> Result<InsertionObservation, CaptureMiss> {
            .success(.init(pid: 1, bundleID: nil, element: nil, inserted: inserted, location: 0, contextBefore: ""))
        }
        func isFocused(_ observation: InsertionObservation) async -> Bool { true }
        func read(_ observation: InsertionObservation) async -> ObservedWindow? { .init(text: after, isClipped: false) }
    }

    private func observe(_ before: String, _ after: String, store: LearningStore) async throws {
        let watcher = EditLearningCoordinator(reader: Field(after), evidence: store, dictionary: DictionaryStore(),
            timing: .init(captureAttempts: [0], check: 300, followUpWindow: 300), isEnabled: { true })
        defer { watcher.stop() }
        watcher.didInsert(before, targetPID: 1, bundleID: nil)
        let limit = Date().addingTimeInterval(3)
        while !watcher.isWatching && Date() < limit { await Task.yield() }
        XCTAssertTrue(watcher.isWatching)
        watcher.dictationWillBegin()
        while watcher.isWatching && Date() < limit { await Task.yield() }
        XCTAssertFalse(watcher.isWatching)
    }

    func testOneFieldObservationCountsOncePerSpellingKey() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let suite = "once-\(UUID().uuidString)"
        let original = UserDefaults.standard.object(forKey: "dictionaryEntries")
        defer {
            UserDefaults.standard.set(original, forKey: "dictionaryEntries")
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let store = LearningStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let dictionary = DictionaryStore()
        for first in ["Mansur", "mansur"] {
            for second in ["Mansur", "mansur"] {
                dictionary.save([])
                store.reset()
                let before = "ask \(first) about \(second) today"
                let after = "ask Mansour about Mansour today"
                try await observe(before, after, store: store)
                XCTAssertTrue(dictionary.entries().isEmpty, before)
                XCTAssertEqual(store.load().pending.count, 1, before)
                try await observe("ask Mansur today", "ask Mansour today", store: store)
                XCTAssertEqual(dictionary.entries().map(\.term), ["Mansour"], before)
                XCTAssertTrue(store.load().pending.isEmpty, before)
            }
        }
    }

    func testUndoStillAppliesAfterTwoHundredOtherDeclines() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let suite = "undo-cap-\(UUID().uuidString)"
        let original = UserDefaults.standard.object(forKey: "dictionaryEntries")
        defer {
            UserDefaults.standard.set(original, forKey: "dictionaryEntries")
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let dictionary = DictionaryStore()
        dictionary.save([])
        func reopen() throws -> LearningStore {
            LearningStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        }
        let evidence = try reopen()
        let coordinator = EditLearningCoordinator(reader: Field(""), evidence: evidence, dictionary: dictionary, isEnabled: { true })
        let before = "ask Mansur today", after = "ask Mansour today"
        coordinator.undo(try XCTUnwrap(coordinator.learnFromFix(original: before, corrected: after)))
        XCTAssertTrue(evidence.load().isDeclined("MANSOUR"))
        for i in 1...200 {
            let item = try XCTUnwrap(dictionary.addLearned(term: "Other\(i)"))
            XCTAssertTrue(dictionary.undoLearned(id: item.id, evidence: evidence))
            if i == 199 {
                XCTAssertTrue(try reopen().load().isDeclined("Mansour"))
                try await observe(before, after, store: reopen())
                XCTAssertTrue(evidence.load().pending.isEmpty)
            }
        }
        let current = try reopen()
        XCTAssertTrue(current.load().isDeclined("Mansour"), "the 201st distinct removal forgot the first")
        try await observe(before, after, store: current)
        try await observe(before, after, store: current)
        XCTAssertTrue(dictionary.entries().isEmpty, "an undone term returned without Allow")
        current.allow(term: "Mansour")
        XCTAssertFalse(current.load().isDeclined("Mansour"))
    }
}
