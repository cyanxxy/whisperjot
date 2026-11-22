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
    /// Whether the term's own casing is written over any casing the model
    /// produced ("iphone" → "iPhone"). Set when an entry is added or imported
    /// (`defaultEnforcesCasing`) and by the toggle. nil — entries saved before
    /// this existed, words learned from a spelling fix — falls back to the
    /// narrow `casingByShape`, so an update never starts rewriting text an
    /// entry left alone before.
    public var enforceCasing: Bool?

    public enum Source: String, Codable, Sendable {
        case manual, csv, auto
    }

    public init(
        term: String, misspelling: String? = nil, starred: Bool = false,
        source: Source = .manual, enforceCasing: Bool? = nil
    ) {
        self.id = UUID()
        self.term = term
        self.misspelling = misspelling
        self.starred = starred
        self.createdAt = Date()
        self.source = source
        self.enforceCasing = enforceCasing
    }

    public var enforcesCasing: Bool { enforceCasing ?? Self.casingByShape(term) }

    /// The casing an entry gets when it says nothing: on only for mixed case
    /// inside a word ("gRPC", "iPhone", "GitHub", "macOS"), whose lowercase
    /// form is never the word meant. Deliberately narrow, because entries
    /// saved before the flag existed read it: widening it would start
    /// rewriting text on update. Pinned by shared/vectors/dictionary.json.
    public static func casingByShape(_ term: String) -> Bool {
        term.split(whereSeparator: \.isWhitespace).contains { word in
            word.contains(where: \.isLowercase) && word.dropFirst().contains(where: \.isUppercase)
        }
    }

    /// The casing stored for a term added or imported now, which the user can
    /// see and flip on the row: `casingByShape`, plus a capitalised name of
    /// several words ("Meta Muse"), plus — when a lexicon is at hand (the
    /// Mac's spelling dictionary) — one capitalised or all-caps word whose
    /// lowercase form is not an ordinary word: "Mansour" and "AWS", not
    /// "Apple" or "IT". Without a lexicon every single word counts as
    /// ordinary, which is the Windows rule. `isOrdinaryWord` gets the
    /// lowercased word, as `EditLearner`'s does.
    public static func defaultEnforcesCasing(
        _ term: String, isOrdinaryWord: (String) -> Bool = { _ in true }
    ) -> Bool {
        if casingByShape(term) { return true }
        guard term.contains(where: \.isUppercase) else { return false }
        if term.contains(where: \.isWhitespace) { return true }
        return !isOrdinaryWord(term.lowercased())
    }

    // Stores written before `source` existed decode as manual — every entry
    // back then was typed or imported by hand, and a decode failure here would
    // read as an EMPTY dictionary (entries() swallows the error).
    private enum CodingKeys: String, CodingKey {
        case id, term, misspelling, starred, createdAt, source, enforceCasing
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        term = try container.decode(String.self, forKey: .term)
        misspelling = try container.decodeIfPresent(String.self, forKey: .misspelling)
        starred = try container.decode(Bool.self, forKey: .starred)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        source = (try? container.decodeIfPresent(Source.self, forKey: .source)) ?? .manual
        enforceCasing = try? container.decodeIfPresent(Bool.self, forKey: .enforceCasing)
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
    public func add(term: String, misspelling: String? = nil, enforceCasing: Bool? = nil) -> Bool {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...60).contains(trimmed.count) else { return false }
        var current = entries()
        guard !current.contains(where: { $0.term.lowercased() == trimmed.lowercased() }) else { return false }
        current.append(DictionaryEntry(
            term: trimmed, misspelling: Self.usableMisspelling(misspelling, for: trimmed),
            enforceCasing: enforceCasing ?? DictionaryEntry.defaultEnforcesCasing(trimmed)
        ))
        save(current)
        return true
    }

    /// Updates an existing entry's term and/or "heard as" misspelling in place,
    /// preserving its star, timestamp and casing toggle. Editing a learned
    /// entry promotes it to manual so the user's change takes user priority.
    /// Returns false if the entry is missing, the term is empty/over-long, or
    /// another entry already owns that term (case-insensitively).
    @discardableResult
    public func update(id: UUID, term: String, misspelling: String?) -> Bool {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...60).contains(trimmed.count) else { return false }
        var current = entries()
        guard let index = current.firstIndex(where: { $0.id == id }) else { return false }
        guard !current.contains(where: { $0.id != id && $0.term.lowercased() == trimmed.lowercased() }) else {
            return false
        }
        let cleanMisspelling = Self.usableMisspelling(misspelling, for: trimmed)
        guard current[index].term != trimmed || current[index].misspelling != cleanMisspelling else {
            return true
        }
        current[index].term = trimmed
        current[index].misspelling = cleanMisspelling
        if current[index].source == .auto {
            current[index].source = .manual
        }
        save(current)
        return true
    }

    /// A "heard as" form worth keeping as a rule: within the term limit,
    /// single-line, and not the term itself. A rule from a word to the same
    /// word (or to its own casing, which the casing flag handles) only rewrites
    /// text for nothing, and the row would show it as a correction. Shared by
    /// manual entry, CSV import, and learned rules.
    static func usableMisspelling(_ misspelling: String?, for term: String) -> String? {
        guard let trimmed = misspelling?.trimmingCharacters(in: .whitespacesAndNewlines),
              (1...60).contains(trimmed.count),
              !trimmed.contains(where: \.isNewline),
              trimmed.lowercased() != term.lowercased() else { return nil }
        return trimmed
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
    public func addLearned(term: String, wrongForm: String? = nil, enforceCasing: Bool? = nil) -> DictionaryEntry? {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...60).contains(trimmed.count), !trimmed.contains(where: \.isNewline) else { return nil }
        let rule = Self.usableMisspelling(wrongForm, for: trimmed)
        var current = entries()
        guard !current.contains(where: { $0.term.lowercased() == trimmed.lowercased() }) else { return nil }
        if let rule, current.contains(where: { $0.misspelling?.lowercased() == rule.lowercased() }) {
            return nil // that wrong form already maps somewhere the user chose
        }
        guard current.filter({ $0.source == .auto }).count < Self.maxLearnedEntries else { return nil }
        let entry = DictionaryEntry(term: trimmed, misspelling: rule, source: .auto, enforceCasing: enforceCasing)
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

    /// Flips whether this term's casing is enforced. Stores the answer
    /// explicitly, so the shape default never decides for it again.
    public func toggleCasing(id: UUID) {
        guard let entry = entries().first(where: { $0.id == id }) else { return }
        setCasing(id: id, enforced: !entry.enforcesCasing)
    }

    public func setCasing(id: UUID, enforced: Bool) {
        var current = entries()
        guard let index = current.firstIndex(where: { $0.id == id }) else { return }
        current[index].enforceCasing = enforced
        save(current)
    }

    /// Sets or clears an entry's "heard as" misspelling.
    public func setMisspelling(id: UUID, misspelling: String?) {
        var current = entries()
        guard let index = current.firstIndex(where: { $0.id == id }) else { return }
        let clean = Self.usableMisspelling(misspelling, for: current[index].term)
        guard current[index].misspelling != clean else { return }
        current[index].misspelling = clean
        save(current)
    }

    /// A casing fix the learner saw for a term the Dictionary already has,
    /// spelled exactly as the user fixed it: turns that entry's casing on.
    /// Returns it when this changed anything.
    ///
    /// `addLearned` adds nothing for a term already here, so without this a
    /// user correcting "kubernetes" to their own entry "Kubernetes" taught
    /// nothing, however often they did it. An entry whose term is cased
    /// differently from the fix is left alone: the user's own spelling wins.
    @discardableResult
    public func enforceLearnedCasing(term: String) -> DictionaryEntry? {
        var current = entries()
        guard let index = current.firstIndex(where: { $0.term == term }),
              !current[index].enforcesCasing else { return nil }
        current[index].enforceCasing = true
        save(current)
        return current[index]
    }

    /// A spelling fix the learner saw for a term the Dictionary already has,
    /// spelled exactly as the user fixed it, when that entry has no "heard as"
    /// rule yet: attaches the rule and returns the updated entry.
    ///
    /// `addLearned` adds nothing for a term already here, so without this a
    /// user who already added "Kubernetes" without a misspelling and keeps
    /// fixing "cooper netties" → "Kubernetes" taught nothing. An existing
    /// misspelling, a differently cased entry, or a wrong form already mapped
    /// elsewhere is left alone: the user's own choices win.
    @discardableResult
    public func addLearnedMisspelling(term: String, wrongForm: String) -> DictionaryEntry? {
        guard let rule = Self.usableMisspelling(wrongForm, for: term) else { return nil }
        var current = entries()
        guard let index = current.firstIndex(where: { $0.term == term }),
              current[index].misspelling?.isEmpty ?? true,
              !current.contains(where: { $0.misspelling?.lowercased() == rule.lowercased() }) else { return nil }
        current[index].misspelling = rule
        save(current)
        return current[index]
    }

    // MARK: - Pipeline inputs

    /// Vocabulary terms sent per request.
    public static let maxVocabularyTerms = 100

    /// The order every capped pipeline input is cut in: starred, then the
    /// words the user typed or imported, then learned ones; newest first
    /// within each.
    ///
    /// Learned words are always the newest entries, and there can be 200 of
    /// them against a 100-term request, so ranking by date alone let a
    /// long-lived install's guesses push every unstarred word the user wrote
    /// out of the request. A guess never outranks the user's own entry.
    public static func prioritized(_ entries: [DictionaryEntry]) -> [DictionaryEntry] {
        entries.sorted {
            if $0.starred != $1.starred { return $0.starred }
            let learned = ($0.source == .auto, $1.source == .auto)
            if learned.0 != learned.1 { return learned.1 }
            return $0.createdAt > $1.createdAt
        }
    }

    public func prioritized() -> [DictionaryEntry] {
        Self.prioritized(entries())
    }

    /// Vocabulary for the cleanup prompt, in `prioritized()` order. Cap 100.
    public func vocabulary() -> [String] {
        prioritized().prefix(Self.maxVocabularyTerms).map(\.term)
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
    /// When the Dictionary plus screen hints exceed `maxVocabularyTerms` (100),
    /// non-starred tail entries yield up to `ScreenVocabulary.maxTerms` (30)
    /// slots so engines that cap at 100 do not silently drop every screen hint.
    /// Starred entries are never evicted.
    public func sanitizedVocabulary(adding extra: [String] = [], maxBytes: Int = 2_048) -> [String] {
        let ranked = Array(prioritized().prefix(Self.maxVocabularyTerms))
        func sanitize(_ term: String) -> String {
            String(
                term.replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                    .prefix(60)
            ).trimmingCharacters(in: .whitespaces)
        }
        var ownTerms: [String] = []
        var seen = Set<String>()
        var ownStarred = 0
        for entry in ranked {
            let clean = sanitize(entry.term)
            guard !clean.isEmpty, seen.insert(clean.lowercased()).inserted else { continue }
            ownTerms.append(clean)
            if entry.starred { ownStarred += 1 }
        }
        var extraTerms: [String] = []
        for term in extra {
            let clean = sanitize(term)
            guard !clean.isEmpty, seen.insert(clean.lowercased()).inserted else { continue }
            extraTerms.append(clean)
        }
        let combined: [String]
        if ownTerms.count + extraTerms.count <= Self.maxVocabularyTerms {
            combined = ownTerms + extraTerms
        } else {
            let reserve = min(
                extraTerms.count,
                min(ScreenVocabulary.maxTerms, max(0, Self.maxVocabularyTerms - ownStarred))
            )
            let ownBudget = Self.maxVocabularyTerms - reserve
            combined = Array(ownTerms.prefix(ownBudget)) + Array(extraTerms.prefix(reserve))
        }
        var used = 0
        var out: [String] = []
        for clean in combined {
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

    /// Every rule the ReplacementEngine applies after the model, in the order
    /// it should prefer them: each entry's explicit wrong→right rule, then a
    /// casing rule (the term, in any case, → the term) for each entry that
    /// enforces casing. Both in `prioritized()` order, so when two entries
    /// claim the same wrong form the user's starred or own entry wins.
    ///
    /// This is the one place the post-model correction is decided, and every
    /// path — every engine, batch and live, the tone pass, the retry queue —
    /// applies what it returns. The bias each service gets before the model
    /// is only a bias (the vendors' own word); this is what makes a term come
    /// out the same whichever service heard it.
    public func replacementRules() -> [ReplacementEngine.Rule] {
        let ranked = prioritized()
        let explicit = ranked.compactMap { entry in
            entry.misspelling.flatMap { $0.isEmpty ? nil : ReplacementEngine.Rule(wrong: $0, right: entry.term) }
        }
        let casing = ranked.filter(\.enforcesCasing).map { ReplacementEngine.Rule(wrong: $0.term, right: $0.term) }
        return explicit + casing
    }

    // MARK: - CSV (data portability)

    /// `casing` is "on", "off", or empty for an entry that never said —
    /// so a toggle survives an export and re-import, and an older file with
    /// two columns still imports.
    public func exportCSV() -> String {
        var lines = ["term,misspelling,casing"]
        for entry in entries() {
            let term = entry.term.replacingOccurrences(of: "\"", with: "\"\"")
            let misspelling = (entry.misspelling ?? "").replacingOccurrences(of: "\"", with: "\"\"")
            let casing = entry.enforceCasing.map { $0 ? "on" : "off" } ?? ""
            lines.append("\"\(term)\",\"\(misspelling)\",\(casing)")
        }
        return lines.joined(separator: "\n")
    }

    /// The `casing` column: on/off (true/false accepted), anything else unset.
    static func parseCasing(_ cell: String) -> Bool? {
        switch cell.lowercased() {
        case "on", "true": return true
        case "off", "false": return false
        default: return nil
        }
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

    /// A `casing` column, when the file has one, decides each new term's
    /// casing; otherwise `isOrdinaryWord` is the lexicon for its default
    /// (`DictionaryEntry.defaultEnforcesCasing`).
    @discardableResult
    public func importCSV(_ csv: String, isOrdinaryWord: ((String) -> Bool)? = nil) -> Int {
        // Strip a leading UTF-8 BOM (Excel and Sheets prepend one), so a header
        // row isn't imported as "\u{feff}term" and the first term stays clean.
        let stripped = csv.hasPrefix("\u{FEFF}") ? String(csv.dropFirst()) : csv
        var lines = splitRecords(stripped)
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
            let misspelling = columns.count > 1 ? Self.usableMisspelling(columns[1], for: term) : nil
            let casing = (columns.count > 2 ? Self.parseCasing(columns[2]) : nil)
                ?? DictionaryEntry.defaultEnforcesCasing(term, isOrdinaryWord: isOrdinaryWord ?? { _ in true })
            current.append(DictionaryEntry(term: term, misspelling: misspelling, source: .csv, enforceCasing: casing))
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
