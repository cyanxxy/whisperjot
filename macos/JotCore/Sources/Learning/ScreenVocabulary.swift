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

/// The names and terms in the text on screen, as vocabulary hints for the
/// dictation about to be transcribed. A terminal running Claude Code shows the
/// file, type and project names the user is about to say; a recogniser told
/// about them spells them right the first time, where no edit could be
/// re-read to learn from.
///
/// Pure: the AX read is ScreenTextReader's, the lexicon is the learner's. The text
/// itself is dropped here; only the terms leave this function.
///
/// The bias is toward sending little. Everything that could be a secret or
/// personal data — anything with digits past a short length, URLs, emails —
/// is dropped before ranking, and ordinary words are never hints.
public enum ScreenVocabulary {
    /// Per dictation. Each hint costs request bytes (and on some services,
    /// money), and past a few dozen they stop helping.
    public static let maxTerms = 30
    /// Bounds the lexicon lookups, which run on the main actor.
    static let maxLexiconChecks = 200

    /// Ranked hints, most useful first.
    ///
    /// - Parameters:
    ///   - known: case-folded terms already sent (the Dictionary), skipped.
    ///   - learner: its `isOrdinary` is the same everyday-word test learning
    ///     uses, so a hint and a learned word are judged alike.
    public static func terms(
        in text: String,
        excluding known: Set<String> = [],
        limit: Int = maxTerms,
        learner: EditLearner
    ) -> [String] {
        var candidates: [String: Candidate] = [:]
        for (position, token) in tokens(in: scrubbed(text)).enumerated() {
            let key = token.lowercased()
            var candidate = candidates[key] ?? Candidate(term: token)
            candidate.count += 1
            candidate.lastSeen = position
            // Prefer the cased form: "Gemini" over "gemini".
            if !candidate.isShaped, isShaped(token) { candidate.term = token }
            candidates[key] = candidate
        }

        let ranked = candidates.values.sorted {
            $0.score != $1.score ? $0.score > $1.score : $0.lastSeen > $1.lastSeen
        }
        var out: [String] = []
        var checks = 0
        for candidate in ranked {
            guard out.count < limit, checks < maxLexiconChecks else { break }
            guard !known.contains(candidate.term.lowercased()) else { continue }
            // A plain lowercase word seen once is as likely a typo as a term.
            guard candidate.isShaped || candidate.count >= 2 else { continue }
            checks += 1
            guard !learner.isOrdinary(candidate.term) else { continue }
            out.append(candidate.term)
        }
        return out
    }

    private struct Candidate {
        var term: String
        var count = 0
        var lastSeen = 0

        var isShaped: Bool { ScreenVocabulary.isShaped(term) }
        /// Identifiers and proper nouns outrank words that are merely unusual.
        var score: Int { count + (isShaped ? 2 : 0) }
    }

    /// Has a capital, or joins words the way identifiers do.
    static func isShaped(_ term: String) -> Bool {
        term.contains(where: \.isUppercase) || term.contains("_") || term.contains("-")
    }

    /// Words worth considering, in order. Dotted names split into their parts
    /// so "DictationController.swift" offers "DictationController".
    static func tokens(in text: String) -> [String] {
        EditLearner.words(in: text)
            .flatMap { $0.text.split(separator: ".").map(String.init) }
            .filter(isCandidate)
    }

    /// 3–40 characters, starts with a letter, and does not look like a key,
    /// hash or ID: those carry digits, and a hint has no use for one.
    static func isCandidate(_ token: String) -> Bool {
        guard (3...40).contains(token.count), let first = token.first, first.isLetter else { return false }
        let digits = token.filter(\.isNumber).count
        if digits > 0, token.count >= 12 || digits * 3 > token.count { return false }
        return true
    }

    /// URLs and email addresses never become hints, nor their pieces.
    static func scrubbed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace)
            .filter { chunk in !chunk.contains("://") && !chunk.contains("@") && !chunk.lowercased().hasPrefix("www.") }
            .joined(separator: " ")
    }
}
