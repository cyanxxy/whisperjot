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

final class CsvVerificationTests: XCTestCase {
    private let store = DictionaryStore()
    private var previous: Any?
    private var directory: URL?

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["JOT_CSV_DIR"])
        previous = UserDefaults.standard.object(forKey: "dictionaryEntries")
        directory = URL(fileURLWithPath: path, isDirectory: true)
        store.save([])
    }

    override func tearDownWithError() throws {
        if directory != nil { UserDefaults.standard.set(previous, forKey: "dictionaryEntries") }
        try super.tearDownWithError()
    }

    private func read(_ url: URL) throws -> String {
        try XCTUnwrap(DictionaryStore.decodeCSV(Data(contentsOf: url)), url.lastPathComponent)
    }

    private func corpus() throws -> [DictionaryEntry] {
        let data = try Data(contentsOf: XCTUnwrap(directory).appendingPathComponent("rows.json"))
        let rows = try JSONDecoder().decode([[String]].self, from: data)
        XCTAssertEqual(rows.count, 820)
        return rows.map { row in
            var entry = DictionaryEntry(term: row[0], misspelling: row[1], starred: row[3] == "on",
                                        source: row[6] == "on" ? .auto : .manual,
                                        enforceCasing: row[2] == "on", misspellingIsLearned: row[4] == "on")
            entry.casingIsChosen = row[5] == "on"
            return entry
        }
    }

    func testExportsKeepAllSevenFields() throws {
        let folder = try XCTUnwrap(directory)
        let expected = try corpus()
        store.save(expected)
        try store.exportCSV().write(to: folder.appendingPathComponent("swift-terms.csv"), atomically: true, encoding: .utf8)
        for source in ["swift", "windows"] {
            store.save([])
            let csv = try read(folder.appendingPathComponent(source + "-terms.csv"))
            let result = store.importCSV(csv)
            XCTAssertEqual(result.imported, expected.count, source)
            XCTAssertEqual(result.leftOut, 0)
            let first = store.entries()
            XCTAssertEqual(store.importCSV(csv).imported, 0)
            XCTAssertEqual(store.entries().map(\.id), first.map(\.id))
            for (saved, wanted) in zip(first, expected) {
                XCTAssertEqual(Data(saved.term.utf8), Data(wanted.term.utf8), source)
                XCTAssertEqual(saved.misspelling, wanted.misspelling)
                XCTAssertEqual(saved.enforceCasing, wanted.enforceCasing)
                XCTAssertEqual(saved.starred, wanted.starred)
                XCTAssertEqual(saved.hasLearnedMisspelling, wanted.hasLearnedMisspelling)
                XCTAssertEqual(saved.casingIsChosen, wanted.casingIsChosen)
                XCTAssertEqual(saved.source == .auto, wanted.source == .auto)
            }
        }
    }

    func testDistinctWindowsKeysSurviveImport() throws {
        let folder = try XCTUnwrap(directory)
        XCTAssertTrue(store.add(term: "σ", misspelling: "First", enforceCasing: false))
        XCTAssertTrue(store.add(term: "ς", misspelling: "Second", enforceCasing: false))
        try store.exportCSV().write(to: folder.appendingPathComponent("swift-keys.csv"), atomically: true, encoding: .utf8)
        store.save([])
        let result = store.importCSV(try read(folder.appendingPathComponent("windows-keys.csv")))
        XCTAssertEqual(result.leftOut, 0)
        XCTAssertEqual(result.imported, 2)
        XCTAssertEqual(store.entries().compactMap(\.misspelling), ["First", "Second"])
        XCTAssertEqual(store.entries().map { Data($0.term.utf8) }, ["Ångstrom", "A\u{30A}ngstrom"].map { Data($0.utf8) })
    }

    func testExcelDialectsPreserveQuotesAndLineBreaks() throws {
        let files = try FileManager.default.contentsOfDirectory(at: XCTUnwrap(directory), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("dialect-") }
        XCTAssertEqual(files.count, 30)
        for file in files {
            store.save([])
            let result = store.importCSV(try read(file))
            XCTAssertEqual(result.imported, 4, file.lastPathComponent)
            XCTAssertEqual(store.entries().map(\.term), ["Zoë,River", "Zoë\tRiver", "Zoë\r\nRiver", "Zoë\"C\"River"])
            for entry in store.entries() {
                XCTAssertEqual(entry.misspelling, "zoe, \"here\"")
                XCTAssertTrue(entry.enforcesCasing && entry.starred && entry.casingIsChosen)
            }
        }
    }

    func testReimportFillsTheNextPageWithoutReplacingExistingTerms() throws {
        XCTAssertTrue(store.add(term: "Existing", misspelling: "unchanged"))
        let csv = try read(XCTUnwrap(directory).appendingPathComponent("limit.csv"))
        var total = 0
        for take in [1000, 1000, 3, 0] {
            let result = store.importCSV(csv)
            total += take
            XCTAssertEqual(result.imported, take)
            XCTAssertEqual(result.leftOut, 2003 - total)
            let entries = DictionaryStore().entries()
            XCTAssertEqual(entries.count, total + 1)
            XCTAssertEqual(entries.first?.misspelling, "unchanged")
            for (i, entry) in entries.dropFirst().enumerated() {
                XCTAssertEqual(entry.term, "Term\(i)")
                XCTAssertEqual(entry.misspelling, "First\(i)")
            }
        }
    }

    func testRestorePreservesTheEffectiveCasingOfALegacyPhrase() {
        store.save([DictionaryEntry(term: "Silver Birch")])
        checkCorrection("silver birch", expected: "silver birch")
    }

    func testRestorePreservesAStarredLearnedCorrection() throws {
        let first = try XCTUnwrap(store.addLearned(term: "Apollo", wrongForm: "Atlas", enforceCasing: false))
        XCTAssertNotNil(store.addLearned(term: "Atlas", enforceCasing: false))
        store.toggleStar(id: first.id)
        checkCorrection("Atlas", expected: "Apollo")
    }

    private func checkCorrection(_ input: String, expected: String) {
        XCTAssertEqual(ReplacementEngine.apply(store.replacementRules(), to: input), expected)
        let csv = store.exportCSV()
        let count = store.entries().count
        store.save([])
        XCTAssertEqual(store.importCSV(csv).imported, count)
        XCTAssertEqual(ReplacementEngine.apply(store.replacementRules(), to: input), expected)
    }
}
