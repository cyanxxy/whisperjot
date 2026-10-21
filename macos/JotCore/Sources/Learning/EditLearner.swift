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

/// One word the user fixed after Jot inserted it (§4.3).
public struct LearnedCorrection: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// Same letters, different case ("kubernetes" → "Kubernetes").
        case casing
        /// Different letters ("Amar" → "Ammaar", "git hub" → "GitHub").
        case spelling
    }

    /// What Jot inserted. Space-joined when several words became one.
    public var wrong: String
    /// What the user changed it to — the dictionary term.
    public var right: String
    public var kind: Kind

    public init(wrong: String, right: String, kind: Kind) {
        self.wrong = wrong
        self.right = right
        self.kind = kind
    }

    /// Evidence identity. The wrong form is case-folded because the model's
    /// casing of its own mistake drifts between dictations; the right form is
    /// not, because its casing is the thing being learned.
    var evidenceKey: String {
        "\(kind.rawValue)|\(wrong.lowercased())|\(right)"
    }
}

/// Pure diff of "what Jot inserted" against "what the field holds now", and the
/// repeated-evidence rule on top. No AX, no storage, no clock — the parts that
/// touch the outside world (AXReadBack, LearningStore, EditLearningCoordinator)
/// feed this and act on what it returns.
///
/// The bias is hard toward learning nothing. A missed word costs the user one
/// manual dictionary entry; a wrong one silently rewrites their future
/// dictations. So every ambiguity — a moved cursor, a rewritten sentence, a
/// fragment at the window edge — resolves to "no correction".
public struct EditLearner: Sendable {
    /// Characters of context on each side of the inserted range (§4.3: "± 20").
    public static let contextRadius = 20
    /// Longer dictations are skipped: the scoped window grows with them, and a
    /// long take is mostly prose the user restructures rather than spells.
    public static let maxInsertedUTF16 = 2_000
    /// Per-check ceiling — a burst of "corrections" is a rewrite, not spelling.
    public static let maxCorrectionsPerCheck = 3

    /// The system lexicon (NSSpellChecker in the app). Receives a lowercased
    /// word; true = an ordinary word that never belongs in the dictionary.
    private let lexicon: @Sendable (String) -> Bool

    public init(isOrdinaryWord: @escaping @Sendable (String) -> Bool = { _ in false }) {
        self.lexicon = isOrdinaryWord
    }

    /// True for stopwords and anything the lexicon knows in lowercase. A word
    /// the lexicon only accepts capitalised ("Kubernetes" but not "kubernetes")
    /// is a proper noun or brand — exactly the dictionary's business.
    public func isOrdinary(_ word: String) -> Bool {
        let folded = word.lowercased()
        return Self.stopwords.contains(folded) || lexicon(folded)
    }

    // MARK: - Diff

    /// Corrections between what was inserted and what the field holds now.
    ///
    /// - Parameters:
    ///   - inserted: the exact string Jot inserted.
    ///   - contextBefore: the text that sat immediately before it at insertion
    ///     time (≤ `contextRadius` chars).
    ///   - window: the field's text as read now, starting at the same offset as
    ///     `contextBefore` did.
    ///   - windowIsClipped: the read stopped before the end of the field, so
    ///     the final word may be a fragment.
    public func corrections(
        inserted: String,
        contextBefore: String,
        window: String,
        windowIsClipped: Bool
    ) -> [LearnedCorrection] {
        guard !inserted.isEmpty, inserted.utf16.count <= Self.maxInsertedUTF16 else { return [] }

        // Locate: the context before the dictation must be untouched, in UTF-16
        // units — AX ranges are UTF-16, and a grapheme split at the window edge
        // reads back identically each time. If it moved, the user edited above
        // or moved things around, and every position below is a guess.
        let prefixUnits = Array(contextBefore.utf16)
        let windowUnits = Array(window.utf16)
        guard windowUnits.count >= prefixUnits.count,
              Array(windowUnits[0..<prefixUnits.count]) == prefixUnits else { return [] }
        let body = String(decoding: windowUnits[prefixUnits.count...], as: UTF16.self)

        let before = Self.words(in: inserted)
        var after = Self.words(in: body)
        if windowIsClipped, let last = after.last, last.endsAtTextEnd {
            after.removeLast() // "Kubern…" is the window edge, not an edit
        }
        guard !before.isEmpty, !after.isEmpty else { return [] }

        let anchors = Self.longestCommonSubsequence(before.map(\.text), after.map(\.text))
        // A long dictation that mostly no longer matches was rewritten, not
        // corrected. Short ones have too few words for a ratio to mean anything;
        // the per-word filters below carry them.
        if before.count >= 3, anchors.count * 2 < before.count { return [] }

        // Walk the gaps between anchors. Every gap is anchored on the left (by
        // the previous match, or by the verified prefix); all but the last are
        // anchored on the right too.
        var found: [LearnedCorrection] = []
        var lastBefore = 0
        var lastAfter = 0
        for (beforeIndex, afterIndex) in anchors {
            found += pair(
                Array(before[lastBefore..<beforeIndex]).map(\.text),
                Array(after[lastAfter..<afterIndex]).map(\.text),
                rightAnchored: true
            )
            lastBefore = beforeIndex + 1
            lastAfter = afterIndex + 1
        }
        found += pair(
            Array(before[lastBefore...]).map(\.text),
            Array(after[lastAfter...]).map(\.text),
            rightAnchored: false
        )

        var seen = Set<LearnedCorrection>()
        let unique = found.filter { seen.insert($0).inserted }
        return unique.count > Self.maxCorrectionsPerCheck ? [] : unique
    }

    /// One gap: the inserted words `wrong` were replaced by the observed `right`.
    private func pair(_ wrong: [String], _ right: [String], rightAnchored: Bool) -> [LearnedCorrection] {
        guard !wrong.isEmpty, !right.isEmpty else { return [] }
        if rightAnchored {
            if wrong.count == right.count, wrong.count <= Self.maxCorrectionsPerCheck {
                return zip(wrong, right).compactMap(classify)
            }
            if right.count == 1, (2...3).contains(wrong.count) {
                return merge(wrong, into: right[0], anchoredBothSides: true).map { [$0] } ?? []
            }
            return [] // a different number of words on each side is rephrasing
        }
        // The last gap also holds whatever trailing context the window caught,
        // so only its START lines up with the inserted words.
        if (2...3).contains(wrong.count), let merged = merge(wrong, into: right[0], anchoredBothSides: false) {
            return [merged]
        }
        guard wrong.count <= Self.maxCorrectionsPerCheck, right.count >= wrong.count else { return [] }
        return zip(wrong, right).compactMap(classify)
    }

    /// Word → word.
    private func classify(_ wrong: String, _ right: String) -> LearnedCorrection? {
        guard wrong != right, isLearnableTerm(right) else { return nil }
        let foldedWrong = wrong.lowercased()
        let foldedRight = right.lowercased()
        if foldedWrong == foldedRight {
            return LearnedCorrection(wrong: wrong, right: right, kind: .casing)
        }
        // ≤ 3 per spec, and never more than half the word: three edits turn
        // "cat" into "dog", which is a different word, not a misspelling.
        let distance = Self.editDistance(foldedWrong, foldedRight)
        guard distance <= Self.spellingBudget(for: right) else { return nil }
        return LearnedCorrection(wrong: wrong, right: right, kind: .spelling)
    }

    /// Several words → one ("git hub" → "GitHub", "cooper netties" → "Kubernetes").
    ///
    /// The joined form within the usual budget is always accepted. A phonetic
    /// mishearing is far past it by edit distance, so it is accepted only with
    /// unchanged words on both sides — then the user demonstrably replaced
    /// exactly these words with exactly this one — and only within half the
    /// longer length, which still rejects unrelated swaps ("big red" → "Kubernetes").
    private func merge(_ wrong: [String], into right: String, anchoredBothSides: Bool) -> LearnedCorrection? {
        guard isLearnableTerm(right) else { return nil }
        let joined = wrong.joined().lowercased()
        let distance = Self.editDistance(joined, right.lowercased())
        let close = distance <= Self.spellingBudget(for: right)
        let similar = anchoredBothSides && distance * 2 <= max(joined.count, right.count)
        guard close || similar else { return nil }
        return LearnedCorrection(wrong: wrong.joined(separator: " "), right: right, kind: .spelling)
    }

    private static func spellingBudget(for right: String) -> Int {
        min(3, max(1, right.count / 2))
    }

    /// Length ≥ 3, has letters, not a number ("1045", "2FA", "3pm"), not ordinary.
    private func isLearnableTerm(_ word: String) -> Bool {
        guard word.count >= 3, let first = word.first,
              !first.isNumber, word.contains(where: \.isLetter) else { return false }
        return !isOrdinary(word)
    }

    // MARK: - Evidence

    /// Folds this check's corrections into the evidence and returns the ones
    /// that crossed their threshold: one sighting for a casing fix (the letters
    /// are already right, only the shape is learned), two for a spelling swap
    /// (one could be the user rephrasing; twice is a pattern).
    public static func accumulate(
        _ corrections: [LearnedCorrection],
        into evidence: inout LearningEvidence,
        now: Date = Date()
    ) -> [LearnedCorrection] {
        evidence.expire(now: now)
        var learned: [LearnedCorrection] = []
        for correction in corrections where !evidence.isDeclined(correction.right) {
            let count = evidence.bump(correction, now: now)
            let threshold = correction.kind == .casing ? 1 : 2
            if count >= threshold {
                evidence.clear(correction)
                learned.append(correction)
            }
        }
        evidence.cap()
        return learned
    }

    /// A fix the user made in History, on a transcript they opened to correct.
    /// That is deliberate, not a field that may have been rephrased, so one
    /// sighting is enough. An undone term stays undone.
    public static func acceptExplicit(
        _ corrections: [LearnedCorrection],
        into evidence: inout LearningEvidence
    ) -> [LearnedCorrection] {
        let accepted = corrections.filter { !evidence.isDeclined($0.right) }
        accepted.forEach { evidence.clear($0) }
        return accepted
    }

    // MARK: - Tokens

    struct Word {
        var text: String
        var endsAtTextEnd: Bool
    }

    /// Words with their outer punctuation stripped. Inner connectors stay when
    /// they sit between word characters, so "don't", "e-mail", "Node.js" and
    /// "snake_case" are one word, while "end." and "(gRPC)" lose the dressing.
    static func words(in text: String) -> [Word] {
        let chars = Array(text)
        var words: [Word] = []
        var current = ""
        func isWordChar(_ char: Character) -> Bool {
            char.isLetter || char.isNumber
        }
        func flush(at index: Int) {
            guard !current.isEmpty else { return }
            words.append(Word(text: current, endsAtTextEnd: index == chars.count))
            current = ""
        }
        for (index, char) in chars.enumerated() {
            if isWordChar(char) {
                current.append(char)
            } else if Self.innerConnectors.contains(char), !current.isEmpty,
                      index + 1 < chars.count, isWordChar(chars[index + 1]) {
                current.append(char)
            } else {
                flush(at: index)
            }
        }
        flush(at: chars.count)
        return words
    }

    private static let innerConnectors: Set<Character> = ["'", "\u{2019}", "-", "_", "."]

    /// Index pairs of the longest common subsequence, in order. Exact match:
    /// a casing fix must surface as a gap, not be swallowed as an anchor.
    static func longestCommonSubsequence(_ lhs: [String], _ rhs: [String]) -> [(Int, Int)] {
        guard !lhs.isEmpty, !rhs.isEmpty else { return [] }
        let width = rhs.count + 1
        var table = [Int](repeating: 0, count: (lhs.count + 1) * width)
        for i in stride(from: lhs.count - 1, through: 0, by: -1) {
            for j in stride(from: rhs.count - 1, through: 0, by: -1) {
                table[i * width + j] = lhs[i] == rhs[j]
                    ? table[(i + 1) * width + j + 1] + 1
                    : max(table[(i + 1) * width + j], table[i * width + j + 1])
            }
        }
        var pairs: [(Int, Int)] = []
        var i = 0
        var j = 0
        while i < lhs.count, j < rhs.count {
            if lhs[i] == rhs[j] {
                pairs.append((i, j))
                i += 1
                j += 1
            } else if table[(i + 1) * width + j] >= table[i * width + j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return pairs
    }

    /// Optimal-string-alignment distance over grapheme clusters: insert, delete,
    /// substitute, and swap two neighbours each cost 1 — "Kubernetse" is one
    /// slip, not two.
    public static func editDistance(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs)
        let b = Array(rhs)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous2 = [Int](repeating: 0, count: b.count + 1)
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                    current[j] = min(current[j], previous2[j - 2] + 1)
                }
            }
            (previous2, previous, current) = (previous, current, previous2)
        }
        return previous[b.count]
    }

    /// Words that are never a dictionary term whatever the lexicon says —
    /// the lexicon is optional (tests, a missing language), this list is not.
    static let stopwords: Set<String> = [
        "a", "about", "above", "after", "again", "against", "all", "also", "am", "an", "and", "any",
        "are", "as", "at", "be", "because", "been", "before", "being", "below", "between", "both",
        "but", "by", "can", "could", "did", "do", "does", "doing", "done", "down", "during", "each",
        "even", "few", "for", "from", "further", "get", "got", "had", "has", "have", "having", "he",
        "her", "here", "hers", "herself", "him", "himself", "his", "how", "i", "if", "in", "into",
        "is", "it", "its", "itself", "just", "let", "like", "made", "make", "many", "may", "me",
        "might", "more", "most", "much", "must", "my", "myself", "need", "new", "no", "nor", "not",
        "now", "of", "off", "ok", "okay", "on", "once", "one", "only", "or", "other", "our", "ours",
        "ourselves", "out", "over", "own", "please", "same", "say", "said", "see", "she", "should",
        "so", "some", "such", "than", "thank", "thanks", "that", "the", "their", "theirs", "them",
        "themselves", "then", "there", "these", "they", "thing", "things", "think", "this", "those",
        "through", "to", "too", "under", "until", "up", "us", "very", "want", "was", "way", "we",
        "well", "were", "what", "when", "where", "which", "while", "who", "whom", "why", "will",
        "with", "would", "yes", "yeah", "yet", "you", "your", "yours", "yourself", "yourselves",
        "don't", "can't", "won't", "isn't", "it's", "i'm", "i've", "i'll", "that's", "there's",
    ]
}
