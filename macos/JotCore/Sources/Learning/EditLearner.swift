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
    ///   - explicit: true when the user deliberately opened History → Fix to
    ///     correct this transcript (lets mid-sentence casing fixes of known
    ///     brands and 2-letter acronyms through without risking auto-learn
    ///     false positives in prose).
    public func corrections(
        inserted: String,
        contextBefore: String,
        window: String,
        windowIsClipped: Bool,
        explicit: Bool = false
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

        let startsAtSentence = Self.endsWithSentenceBoundary(contextBefore)
        let before = Self.words(in: inserted, startsAtSentenceBoundary: startsAtSentence)
        var after = Self.words(in: body, startsAtSentenceBoundary: startsAtSentence)
        if windowIsClipped, let last = after.last, last.endsAtTextEnd {
            after.removeLast() // "Kubern…" is the window edge, not an edit
        }
        guard !before.isEmpty, !after.isEmpty else { return [] }

        let anchors = Self.longestCommonSubsequence(before.map(\.text), after.map(\.text))
        // A longer dictation that mostly no longer matches was rewritten, not
        // corrected. Short takes (≤ 4 words) can have a single 2–3 word term
        // fixed ("write c plus plus" → "write C++", "use apple speech" →
        // "use Apple Speech"), leaving fewer than half the words as anchors;
        // the per-word/merge filters below carry those.
        if before.count >= 5, anchors.count * 2 < before.count { return [] }

        // Walk the gaps between anchors. Every gap is anchored on the left (by
        // the previous match, or by the verified prefix); all but the last are
        // anchored on the right too.
        var found: [LearnedCorrection] = []
        var lastBefore = 0
        var lastAfter = 0
        for (beforeIndex, afterIndex) in anchors {
            found += pair(
                Array(before[lastBefore..<beforeIndex]),
                Array(after[lastAfter..<afterIndex]),
                rightAnchored: true,
                atEndOfText: false,
                explicit: explicit
            )
            lastBefore = beforeIndex + 1
            lastAfter = afterIndex + 1
        }
        found += pair(
            Array(before[lastBefore...]),
            Array(after[lastAfter...]),
            rightAnchored: false,
            atEndOfText: !windowIsClipped,
            explicit: explicit
        )

        let unique = Self.uniqueCorrections(found)
        return unique.count > Self.maxCorrectionsPerCheck ? [] : unique
    }

    /// One gap: the inserted words `wrong` were replaced by the observed `right`.
    private func pair(
        _ wrong: [Word],
        _ right: [Word],
        rightAnchored: Bool,
        atEndOfText: Bool,
        explicit: Bool
    ) -> [LearnedCorrection] {
        guard !wrong.isEmpty, !right.isEmpty else { return [] }
        if rightAnchored {
            if wrong.count == right.count, wrong.count <= Self.maxCorrectionsPerCheck {
                if (2...3).contains(wrong.count),
                   let phrase = properPhrase(wrong, right, explicit: explicit) {
                    return [phrase]
                }
                return zip(wrong, right).compactMap { classify($0, $1, explicit: explicit) }
            }
            if right.count == 1, (2...3).contains(wrong.count) {
                return merge(wrong, into: right[0], anchoredBothSides: true, explicit: explicit).map { [$0] } ?? []
            }
            if wrong.count == 1, (2...3).contains(right.count) {
                return split(wrong[0], into: right).map { [$0] } ?? []
            }
            return [] // a different number of words on each side is rephrasing
        }
        // The last gap may also hold trailing text the window caught, so only
        // its start lines up — EXCEPT when the read reached the end of the
        // field/transcript (`atEndOfText`) and only the replacement sits there.
        if (2...3).contains(wrong.count),
           let merged = merge(
               wrong, into: right[0],
               anchoredBothSides: atEndOfText && right.count == 1,
               explicit: explicit
           ) {
            return [merged]
        }
        if wrong.count == 1, atEndOfText, (2...3).contains(right.count),
           let splitted = split(wrong[0], into: right) {
            return [splitted]
        }
        guard wrong.count <= Self.maxCorrectionsPerCheck, right.count >= wrong.count else { return [] }
        let alignedRight = Array(right.prefix(wrong.count))
        if (2...3).contains(wrong.count),
           let phrase = properPhrase(wrong, alignedRight, explicit: explicit) {
            return [phrase]
        }
        return zip(wrong, alignedRight).compactMap { classify($0, $1, explicit: explicit) }
    }

    /// Word → word.
    private func classify(_ wrong: Word, _ right: Word, explicit: Bool) -> LearnedCorrection? {
        guard wrong.text != right.text else { return nil }
        let foldedWrong = wrong.text.lowercased()
        let foldedRight = right.text.lowercased()
        let isCasing = foldedWrong == foldedRight
        guard isLearnableTerm(
            right.text,
            startsSentence: right.startsSentence,
            isSpellingSwap: !isCasing,
            explicit: explicit
        ) else { return nil }
        if isCasing {
            return LearnedCorrection(wrong: wrong.text, right: right.text, kind: .casing)
        }
        // ≤ 3 per spec, and never more than half the word: three edits turn
        // "cat" into "dog", which is a different word, not a misspelling.
        let distance = Self.editDistance(foldedWrong, foldedRight)
        guard distance <= Self.spellingBudget(forLength: right.text.count) else { return nil }
        return LearnedCorrection(wrong: wrong.text, right: right.text, kind: .spelling)
    }

    /// Several words → one ("git hub" → "GitHub", "cooper netties" → "Kubernetes",
    /// "c sharp" → "C#", "dot net" → ".NET").
    ///
    /// The joined form within the usual budget is always accepted. A phonetic
    /// mishearing is far past it by edit distance, so it is accepted only when
    /// bounded on both sides (unchanged word or end-of-field on the right) and
    /// only within half the longer length, which still rejects unrelated swaps
    /// ("big red" → "Kubernetes").
    private func merge(
        _ wrong: [Word],
        into right: Word,
        anchoredBothSides: Bool,
        explicit: Bool
    ) -> LearnedCorrection? {
        guard isLearnableTerm(
            right.text,
            startsSentence: right.startsSentence,
            isSpellingSwap: true,
            explicit: explicit
        ) else { return nil }
        let joined = wrong.map(\.text).joined().lowercased()
        let foldedRight = right.text.lowercased()
        let spokenRight = Self.spokenSymbolForm(foldedRight)
        let rawDistance = Self.editDistance(joined, foldedRight)
        let spokenDistance = spokenRight == foldedRight ? rawDistance : Self.editDistance(joined, spokenRight)
        let distance = min(rawDistance, spokenDistance)
        let targetLength = spokenDistance < rawDistance ? spokenRight.count : right.text.count
        let close = distance <= Self.spellingBudget(forLength: targetLength)
        let similar = anchoredBothSides && distance * 2 <= max(joined.count, targetLength)
        guard close || similar else { return nil }
        return LearnedCorrection(
            wrong: wrong.map(\.text).joined(separator: " "),
            right: right.text,
            kind: .spelling
        )
    }

    /// One word → 2–3 word proper name ("openai" → "Open AI",
    /// "claudecode" → "Claude Code"). Sentence-start capitalization alone on
    /// an ordinary compound split ("Weekend" → "Week end") does not qualify.
    private func split(_ wrong: Word, into right: [Word]) -> LearnedCorrection? {
        let rightTexts = right.map(\.text)
        let hasProperCapitalization = right.enumerated().contains { index, word in
            if index == 0, word.startsSentence {
                return DictionaryEntry.casingByShape(word.text)
                    || (Self.startsWithUppercase(word.text) && !isOrdinary(word.text))
            }
            return Self.startsWithUppercase(word.text) || DictionaryEntry.casingByShape(word.text)
        }
        guard hasProperCapitalization,
              rightTexts.allSatisfy({ $0.contains(where: \.isLetter) }),
              let first = rightTexts.first, let last = rightTexts.last,
              !Self.stopwords.contains(first.lowercased()),
              !Self.stopwords.contains(last.lowercased()) else { return nil }
        let joinedRight = rightTexts.joined().lowercased()
        let foldedWrong = wrong.text.lowercased()
        guard Self.editDistance(foldedWrong, joinedRight) <= Self.spellingBudget(forLength: joinedRight.count) else {
            return nil
        }
        return LearnedCorrection(
            wrong: wrong.text,
            right: rightTexts.joined(separator: " "),
            kind: .spelling
        )
    }

    /// 2–3 adjacent words fixed into a capitalized proper name ("apple speech" →
    /// "Apple Speech", "claude code" → "Claude Code", "meta muse" → "Meta Muse",
    /// "clod code" → "Claude Code").
    private func properPhrase(_ wrong: [Word], _ right: [Word], explicit: Bool) -> LearnedCorrection? {
        let wrongTexts = wrong.map(\.text)
        let rightTexts = right.map(\.text)
        guard wrongTexts != rightTexts,
              rightTexts.allSatisfy({ Self.startsWithUppercase($0) && $0.contains(where: \.isLetter) }),
              let first = rightTexts.first, let last = rightTexts.last,
              !Self.stopwords.contains(first.lowercased()),
              !Self.stopwords.contains(last.lowercased()) else { return nil }
        if right[0].startsSentence {
            // At a sentence start, auto-learn avoids gluing Title Case headings;
            // even in History Fix, "Hello Kubernetes" falls through to per-word
            // so "Hello" isn't glued onto an already-unknown term.
            guard explicit else { return nil }
            if isOrdinary(right[0].text), right.dropFirst().contains(where: { !isOrdinary($0.text) }) {
                return nil
            }
        }
        for (w, r) in zip(wrongTexts, rightTexts) {
            let fw = w.lowercased()
            let fr = r.lowercased()
            if fw != fr, Self.editDistance(fw, fr) > Self.spellingBudget(forLength: r.count) {
                return nil
            }
        }
        let wrongJoined = wrongTexts.joined(separator: " ")
        let rightJoined = rightTexts.joined(separator: " ")
        let kind: LearnedCorrection.Kind = wrongJoined.lowercased() == rightJoined.lowercased() ? .casing : .spelling
        return LearnedCorrection(wrong: wrongJoined, right: rightJoined, kind: kind)
    }

    private static func spellingBudget(forLength length: Int) -> Int {
        min(3, max(1, length / 2))
    }

    /// Expands programming-language symbols to their spoken form for `merge`
    /// comparison only ("C#" → "csharp", "C++" → "cplusplus", ".NET" → "dotnet").
    private static func spokenSymbolForm(_ lowered: String) -> String {
        guard lowered.contains("+") || lowered.contains("#") || lowered.hasPrefix(".") else { return lowered }
        var out = ""
        for (index, char) in lowered.enumerated() {
            if index == 0, char == "." {
                out += "dot"
            } else if char == "+" {
                out += "plus"
            } else if char == "#" {
                out += "sharp"
            } else {
                out.append(char)
            }
        }
        return out
    }

    /// "TypeScript", "YouTube": capitalised parts of two or more letters each.
    /// A slip of the Shift key ("wOrk", "WOrk") does not have this shape.
    private static func isCapitalizedCompound(_ word: String) -> Bool {
        guard startsWithUppercase(word) else { return false }
        let characters = Array(word)
        return characters.indices.allSatisfy { index in
            !characters[index].isUppercase || (index + 1 < characters.count && characters[index + 1].isLowercase)
        }
    }

    private static func startsWithUppercase(_ word: String) -> Bool {
        word.first?.isUppercase == true
    }

    /// Learnable terms:
    /// - 3+ chars not starting with a digit: anything outside the system
    ///   lexicon, OR a mid-sentence capitalized proper noun/brand ("Claude",
    ///   "Gemini", "Linear", "Stripe") in a spelling swap or explicit History Fix.
    /// - Digit-prefixed brands with uppercase letters ("1Password", "2FA"),
    ///   excluding bare numbers, times ("3PM") and ordinals ("2nd").
    /// - 2-letter ALL-CAPS acronyms ("UI", "AI", "PR") and 2-char symbol
    ///   names ("C#", "F#").
    private func isLearnableTerm(
        _ word: String,
        startsSentence: Bool,
        isSpellingSwap: Bool,
        explicit: Bool
    ) -> Bool {
        guard !word.isEmpty, let first = word.first, word.contains(where: \.isLetter) else { return false }
        let folded = word.lowercased()
        guard !Self.stopwords.contains(folded) else { return false }

        if first.isNumber {
            guard word.count >= 3 else { return false }
            let letters = word.filter(\.isLetter)
            guard letters.count >= 2, letters.contains(where: \.isUppercase) else { return false }
            let trailing = word.drop(while: \.isNumber).lowercased()
            return !Self.numberSuffixes.contains(trailing)
        }

        // Mixed-case brands/identifiers ("iPhone", "gRPC", "TypeScript"),
        // underscore identifiers ("snake_case"), symbol names ("C++", "C#",
        // "F#"), and dot-prefixed brands (".NET") are never ordinary prose
        // words even if a spell checker accepts their lowercased form. The
        // exception is a stray capital in an everyday word ("wOrk", "WOrk"):
        // one casing sighting is enough to learn, so a typo must not count.
        if let last = word.last, (last == "#" || last == "+"), first.isLetter && first.isUppercase {
            return word.count >= 2
        }
        if first == ".", word.count >= 3 {
            let rest = word.dropFirst()
            return rest.first?.isUppercase == true && rest.contains(where: \.isLetter)
        }
        if word.contains("_") {
            return word.count >= 3
        }
        if DictionaryEntry.casingByShape(word) {
            return word.count >= 3 && (explicit || !isOrdinary(word) || Self.isCapitalizedCompound(word))
        }

        if word.count == 2 {
            if word.allSatisfy({ $0.isLetter && $0.isUppercase }) {
                return explicit || !isOrdinary(word)
            }
            return false
        }

        guard word.count >= 3 else { return false }
        if !isOrdinary(word) { return true }
        return !startsSentence && Self.startsWithUppercase(word) && (isSpellingSwap || explicit)
    }

    private static let numberSuffixes: Set<String> = ["am", "pm", "st", "nd", "rd", "th"]

    // MARK: - Evidence

    /// Keep the first occurrence of each key, even when callers supply a batch
    /// directly instead of going through the field diff.
    private static func uniqueCorrections(_ corrections: [LearnedCorrection]) -> [LearnedCorrection] {
        var seen = Set<String>()
        return corrections.filter { seen.insert($0.evidenceKey).inserted }
    }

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
        for correction in uniqueCorrections(corrections) where !evidence.isDeclined(correction.right) {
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
        let accepted = uniqueCorrections(corrections).filter { !evidence.isDeclined($0.right) }
        accepted.forEach { evidence.clear($0) }
        return accepted
    }

    // MARK: - Tokens

    struct Word {
        var text: String
        var endsAtTextEnd: Bool
        var startsSentence: Bool
    }

    static func endsWithSentenceBoundary(_ contextBefore: String) -> Bool {
        var trimmed = contextBefore[...]
        while let last = trimmed.last, last == " " || last == "\t" {
            trimmed = trimmed.dropLast()
        }
        guard let last = trimmed.last else { return true }
        return Self.contextSentenceEnders.contains(last)
    }

    /// Words with their outer punctuation stripped. Inner connectors stay when
    /// they sit between word characters ("don't", "e-mail", "Node.js",
    /// "snake_case"), leading `.` stays before a letter (".NET"), and trailing
    /// `+`/`#` stay attached to a letter-bearing word ("C++", "C#", "F#"),
    /// while "end." and "(gRPC)" lose the dressing.
    static func words(in text: String, startsAtSentenceBoundary: Bool = true) -> [Word] {
        let chars = Array(text)
        var words: [Word] = []
        var current = ""
        var sentenceBoundary = startsAtSentenceBoundary
        var wordStartsSentence = startsAtSentenceBoundary
        func isWordChar(_ char: Character) -> Bool {
            char.isLetter || char.isNumber
        }
        func startIfNeeded() {
            if current.isEmpty {
                wordStartsSentence = sentenceBoundary
                sentenceBoundary = false
            }
        }
        func flush(at index: Int) {
            guard !current.isEmpty else { return }
            words.append(Word(
                text: current,
                endsAtTextEnd: index == chars.count,
                startsSentence: wordStartsSentence
            ))
            current = ""
        }
        for (index, char) in chars.enumerated() {
            if isWordChar(char) {
                startIfNeeded()
                current.append(char)
            } else if current.isEmpty, char == ".",
                      index == 0 || chars[index - 1] != ".",
                      index + 1 < chars.count, chars[index + 1].isLetter {
                startIfNeeded()
                current.append(char)
            } else if Self.innerConnectors.contains(char), !current.isEmpty,
                      index + 1 < chars.count, isWordChar(chars[index + 1]) {
                current.append(char)
            } else if (char == "+" || char == "#"), !current.isEmpty,
                      current.contains(where: \.isLetter),
                      Self.isTrailingSymbolRun(in: chars, from: index) {
                current.append(char)
            } else {
                flush(at: index)
                if Self.sentenceEnders.contains(char) {
                    sentenceBoundary = true
                }
            }
        }
        flush(at: chars.count)
        return words
    }

    private static func isTrailingSymbolRun(in chars: [Character], from index: Int) -> Bool {
        var cursor = index
        while cursor < chars.count, chars[cursor] == "+" || chars[cursor] == "#" {
            cursor += 1
        }
        return cursor == chars.count || !(chars[cursor].isLetter || chars[cursor].isNumber)
    }

    private static let innerConnectors: Set<Character> = ["'", "\u{2019}", "-", "_", "."]
    private static let sentenceEnders: Set<Character> = [".", "!", "?", "\n", "\r", "\r\n"]
    private static let contextSentenceEnders: Set<Character> = [".", "!", "?", "\n", "\r", "\r\n", ":"]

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
