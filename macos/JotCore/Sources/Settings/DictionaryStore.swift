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

import Foundation

public extension Notification.Name {
    /// Posted after every dictionary write. Words now arrive from outside the
    /// Dictionary view (learned from an edit, undone from the pill), so an
    /// open view has to hear about them.
    static let jotDictionaryDidChange = Notification.Name("com.ammaar.jot.dictionary-changed")
}

/// The personal dictionary: terms (spelling hints fed to the cleanup prompt) and
/// explicit wrong→right rules (enforced deterministically post-model).
/// UserDefaults-backed — entries are small and this keeps v1 dependency-free.
public struct DictionaryEntry: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    /// The correct term ("Kubernetes", "Ammaar", "gRPC"). 1–60 chars.
    public var term: String
    /// Optional misspelling the model tends to produce ("cooper netties").
    public var misspelling: String?
    public var starred: Bool
    public var createdAt: Date
    /// Where the entry came from (§4.1). Auto entries carry the sparkle badge
    /// and are the only ones undo may remove.
    public var source: Source

    public enum Source: String, Codable, Sendable {
        case manual, csv, auto
    }

    public init(term: String, misspelling: String? = nil, starred: Bool = false, source: Source = .manual) {
        self.id = UUID()
        self.term = term
        self.misspelling = misspelling
        self.starred = starred
        self.createdAt = Date()
        self.source = source
    }

    // Stores written before `source` existed decode as manual — every entry
    // back then was typed or imported by hand, and a decode failure here would
    // read as an EMPTY dictionary (entries() swallows the error).
    private enum CodingKeys: String, CodingKey {
        case id, term, misspelling, starred, createdAt, source
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        term = try container.decode(String.self, forKey: .term)
        misspelling = try container.decodeIfPresent(String.self, forKey: .misspelling)
        starred = try container.decode(Bool.self, forKey: .starred)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        source = (try? container.decodeIfPresent(Source.self, forKey: .source)) ?? .manual
    }
}

public struct DictionaryStore: Sendable {
    private static let key = "dictionaryEntries"
    // Computed, not a stored global: UserDefaults is not Sendable, and
    // `.standard` is the framework's own cached singleton either way.
    private static var defaults: UserDefaults { .standard }

    public init() {}

    /// Where a stored Dictionary that would not decode is kept, byte for byte.
    static let unreadableKey = "dictionaryEntries.unreadable"

    public func entries() -> [DictionaryEntry] {
        guard let data = Self.defaults.data(forKey: Self.key) else { return [] }
        if let entries = try? JSONDecoder().decode([DictionaryEntry].self, from: data) {
            return entries
        }
        // Every write is load-change-save, so answering "empty" here meant the
        // next added or learned word saved a one-entry Dictionary over the
        // user's whole list. Two things stop that: the bytes are kept aside
        // before anything can overwrite them, and each entry is decoded on its
        // own, so one bad entry costs that entry rather than all of them.
        if Self.defaults.data(forKey: Self.unreadableKey) != data {
            Self.defaults.set(data, forKey: Self.unreadableKey)
        }
        let salvaged = (try? JSONDecoder().decode([Salvaged].self, from: data))?.compactMap(\.entry) ?? []
        Log.learning.error("stored Dictionary did not decode — kept a copy, salvaged \(salvaged.count, privacy: .public) entries")
        return salvaged
    }

    /// An array element that decodes to nil instead of failing the array.
    private struct Salvaged: Decodable {
        let entry: DictionaryEntry?

        init(from decoder: Decoder) throws {
            entry = try? DictionaryEntry(from: decoder)
        }
    }

    public func save(_ entries: [DictionaryEntry]) {
        if let data = try? JSONEncoder().encode(entries) {
            Self.defaults.set(data, forKey: Self.key)
            NotificationCenter.default.post(name: .jotDictionaryDidChange, object: nil)
        }
    }

    @discardableResult
    public func add(term: String, misspelling: String? = nil) -> Bool {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...60).contains(trimmed.count) else { return false }
        var current = entries()
        guard !current.contains(where: { $0.term.lowercased() == trimmed.lowercased() }) else { return false }
        current.append(DictionaryEntry(term: trimmed, misspelling: misspelling?.trimmingCharacters(in: .whitespacesAndNewlines)))
        save(current)
        return true
    }

    public func remove(id: UUID) {
        save(entries().filter { $0.id != id })
    }

    // MARK: - Learned from edits (§4.3)

    /// Auto entries are capped so a long-lived install's Dictionary stays one
    /// the user can read through. The cap does not protect the request —
    /// it is larger than vocabulary()'s 100 — `prioritized()` does that.
    public static let maxLearnedEntries = 200

    /// Adds a word learned from the user's edit. Returns nil — and adds nothing
    /// — when the term (or that wrong form) is already known, or at the cap:
    /// the user's own entries always win over a guess.
    @discardableResult
    public func addLearned(term: String, wrongForm: String? = nil) -> DictionaryEntry? {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...60).contains(trimmed.count), !trimmed.contains(where: \.isNewline) else { return nil }
        let rule = wrongForm
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { (1...60).contains($0.count) && $0.lowercased() != trimmed.lowercased() ? $0 : nil }
        var current = entries()
        guard !current.contains(where: { $0.term.lowercased() == trimmed.lowercased() }) else { return nil }
        if let rule, current.contains(where: { $0.misspelling?.lowercased() == rule.lowercased() }) {
            return nil // that wrong form already maps somewhere the user chose
        }
        guard current.filter({ $0.source == .auto }).count < Self.maxLearnedEntries else { return nil }
        let entry = DictionaryEntry(term: trimmed, misspelling: rule, source: .auto)
        current.append(entry)
        save(current)
        return entry
    }

    /// Undo for a learned word: removes it AND tells the learner never to
    /// learn it again, or the next identical edit would bring it straight
    /// back. Manual and CSV entries are not touched — returns false.
    @discardableResult
    public func undoLearned(id: UUID, evidence: LearningStore = LearningStore()) -> Bool {
        var current = entries()
        guard let index = current.firstIndex(where: { $0.id == id && $0.source == .auto }) else { return false }
        let removed = current.remove(at: index)
        save(current)
        evidence.decline(term: removed.term)
        return true
    }

    public func toggleStar(id: UUID) {
        var current = entries()
        if let index = current.firstIndex(where: { $0.id == id }) {
            current[index].starred.toggle()
            save(current)
        }
    }

    // MARK: - Pipeline inputs

    /// The order every capped pipeline input is cut in: starred, then the
    /// words the user typed or imported, then learned ones; newest first
    /// within each.
    ///
    /// Learned words are always the newest entries, and there can be 200 of
    /// them against a 100-term request, so ranking by date alone let a
    /// long-lived install's guesses push every unstarred word the user wrote
    /// out of the request. A guess never outranks the user's own entry.
    private func prioritized() -> [DictionaryEntry] {
        entries().sorted {
            if $0.starred != $1.starred { return $0.starred }
            let learned = ($0.source == .auto, $1.source == .auto)
            if learned.0 != learned.1 { return learned.1 }
            return $0.createdAt > $1.createdAt
        }
    }

    /// Vocabulary for the cleanup prompt, in `prioritized()` order. Cap 100.
    public func vocabulary() -> [String] {
        prioritized().prefix(100).map(\.term)
    }

    /// Vocabulary as it goes over the wire — the SHARED sanitizer for both the
    /// cleanup prompt and the transcription request's `custom_vocabulary`.
    ///
    /// Dictionary entries are user/CSV data, so newlines are stripped and each
    /// term capped (audit L31: a crafted entry must not be able to smuggle its
    /// own instruction line into the prompt). Both consumers call this so they
    /// cannot drift apart, and a total-byte ceiling bounds the request whatever
    /// the per-term caps allow. Only CORRECT terms — never misspellings; biasing
    /// a recogniser toward "cooper netties" is actively harmful, and spellings()
    /// sits close enough to be wired up by accident.
    ///
    /// `extra` (screen hints) goes after the Dictionary, so the user's own terms
    /// keep the budget first, and a hint the Dictionary already has is dropped.
    public func sanitizedVocabulary(adding extra: [String] = [], maxBytes: Int = 2_048) -> [String] {
        let own = vocabulary()
        let known = Set(own.map { $0.lowercased() })
        var used = 0
        var out: [String] = []
        for term in own + extra.filter({ !known.contains($0.lowercased()) }) {
            let clean = String(
                term.replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                    .prefix(60)
            ).trimmingCharacters(in: .whitespaces)
            guard !clean.isEmpty else { continue }
            let cost = clean.utf8.count + 1
            guard used + cost <= maxBytes else { break } // truncate from the END: starred survive
            used += cost
            out.append(clean)
        }
        return out
    }

    /// Spelling hints for the prompt (top 10 with misspellings) — in the same
    /// order as vocabulary(): "Starred words are prioritized" must be true for
    /// both prompt inputs, not just one.
    public func spellings() -> [(wrong: String, right: String)] {
        prioritized()
            .compactMap { entry in
                entry.misspelling.flatMap { $0.isEmpty ? nil : (wrong: $0, right: entry.term) }
            }
            .prefix(10)
            .map { $0 }
    }

    /// Deterministic rules for the ReplacementEngine (ALL entries with misspellings).
    public func replacementRules() -> [ReplacementEngine.Rule] {
        entries().compactMap { entry in
            entry.misspelling.flatMap { $0.isEmpty ? nil : ReplacementEngine.Rule(wrong: $0, right: entry.term) }
        }
    }

    // MARK: - CSV (data portability)

    public func exportCSV() -> String {
        var lines = ["term,misspelling"]
        for entry in entries() {
            let term = entry.term.replacingOccurrences(of: "\"", with: "\"\"")
            let misspelling = (entry.misspelling ?? "").replacingOccurrences(of: "\"", with: "\"\"")
            lines.append("\"\(term)\",\"\(misspelling)\"")
        }
        return lines.joined(separator: "\n")
    }

    /// Quote-aware record splitter: CRLF endings and RFC-4180 quoted newlines
    /// both broke the naive \n split (dropped/mangled rows while reporting
    /// success — production pass 2).
    private func splitRecords(_ csv: String) -> [String] {
        var records: [String] = []
        var current = ""
        var inQuotes = false
        for char in csv {
            if char == "\"" {
                inQuotes.toggle()
                current.append(char)
            } else if !inQuotes, char == "\n" || char == "\r" || char == "\r\n" {
                if !current.isEmpty { records.append(current) }
                current = ""
            } else {
                current.append(char)
            }
        }
        if !current.isEmpty { records.append(current) }
        return records
    }

    @discardableResult
    public func importCSV(_ csv: String) -> Int {
        var lines = splitRecords(csv)
        // Only drop the first line when its first CELL is exactly a header word —
        // hasPrefix("term") would eat a real first entry like "terminal" from a
        // headerless file (audit L30 + settings live-audit).
        if let first = lines.first {
            let firstCell = parseCSVLine(first).first?.lowercased() ?? ""
            if ["term", "word", "phrase"].contains(firstCell) {
                lines.removeFirst()
            }
        }
        // Batch: one load + one save. Per-row add() re-decodes the whole store
        // from UserDefaults every time — O(n²) and a visible hitch at the cap.
        var current = entries()
        var seen = Set(current.map { $0.term.lowercased() })
        var imported = 0
        for line in lines where imported < 1000 {
            let columns = parseCSVLine(line)
            guard let rawTerm = columns.first else { continue }
            let term = rawTerm.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...60).contains(term.count), !seen.contains(term.lowercased()) else { continue }
            let misspelling = columns.count > 1 && !columns[1].isEmpty ? columns[1] : nil
            current.append(DictionaryEntry(term: term, misspelling: misspelling, source: .csv))
            seen.insert(term.lowercased())
            imported += 1
        }
        if imported > 0 {
            save(current)
        }
        return imported
    }

    private func parseCSVLine(_ line: String) -> [String] {
        var columns: [String] = []
        var current = ""
        var inQuotes = false
        let chars = Array(line)
        var index = 0
        while index < chars.count {
            let char = chars[index]
            switch (char, inQuotes) {
            case ("\"", true) where index + 1 < chars.count && chars[index + 1] == "\"":
                current.append("\"") // RFC 4180 escaped quote (audit L30)
                index += 1
            case ("\"", _):
                inQuotes.toggle()
            case (",", false):
                columns.append(current)
                current = ""
            default:
                current.append(char)
            }
            index += 1
        }
        columns.append(current)
        return columns.map { $0.trimmingCharacters(in: .whitespaces) }
    }
}
