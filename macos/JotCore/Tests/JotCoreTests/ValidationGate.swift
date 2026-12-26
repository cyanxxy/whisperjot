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

/// The "never insert garbage" gate (<1ms, runs between cleanup and insertion).
///
/// Defends against the documented failure modes of prompted cleanup models
/// (OpenWhispr #833, brainwave #17): answering the dictation instead of cleaning
/// it, paraphrase drift, hallucinated expansion, and content-dropping. Because the
/// transcribe model gives us a true raw reference, this is the strong two-call
/// gate from the product spec. On rejection the caller inserts the raw transcript
/// (which already has punctuation — high-quality fallback).
public enum ValidationGate {
    public struct Verdict: Equatable, Sendable {
        public let accepted: Bool
        public let reason: String?
        static let ok = Verdict(accepted: true, reason: nil)
        static func fail(_ reason: String) -> Verdict { Verdict(accepted: false, reason: reason) }
    }

    // Tuned against the live probe fixtures (see ValidationGateTests). Constants
    // deliberately generous: self-correction collapse legitimately halves a
    // transcript; answer-mode diverges in *content*, which containment catches.
    static let minLengthRatio = 0.20
    static let maxLengthRatio = 1.60
    static let minContainment = 0.50
    static let minTrigramSimilarity = 0.55

    /// Strips model artifacts that are not failures: code fences, "CLEAN:"/"Transcript:"
    /// labels, wrapping quotes.
    public static func stripArtifacts(_ text: String) -> String {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("```") {
            s = s.replacingOccurrences(of: "```[a-z]*\n?", with: "", options: .regularExpression)
            s = s.replacingOccurrences(of: "```", with: "")
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for label in ["CLEAN:", "Clean:", "Transcript:", "TRANSCRIPT:"] where s.hasPrefix(label) {
            s = String(s.dropFirst(label.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if s.count > 1, s.hasPrefix("\""), s.hasSuffix("\"") {
            s = String(s.dropFirst().dropLast())
        }
        return s
    }

    public static func validate(raw: String, cleaned: String) -> Verdict {
        let rawWords = contentWords(of: raw)
        let cleanWords = contentWords(of: cleaned)

        if cleanWords.isEmpty {
            return rawWords.isEmpty ? .ok : .fail("empty_output")
        }
        // Answer-preamble check: an answering model PREPENDS words that are not in
        // the dictation; a faithful cleanup preserves the speaker's opener. So the
        // pattern only fires when the cleaned text's first word differs from the
        // raw's first word — otherwise a dictation that starts with "Okay," would
        // be rejected for keeping its own opener (first dogfood field bug).
        if answerPattern.firstMatch(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)) != nil,
           cleanWords.first != rawWords.first {
            return .fail("answer_pattern")
        }
        for phrase in ["as an ai", "language model"] {
            if cleaned.range(of: phrase, options: .caseInsensitive) != nil,
               raw.range(of: phrase, options: .caseInsensitive) == nil {
                return .fail("ai_selfreference")
            }
        }
        guard !rawWords.isEmpty else { return .ok }
        if lostNegation(raw: rawWords, cleaned: cleanWords) { return .fail("negation_lost") }

        let ratio = Double(cleanWords.count) / Double(rawWords.count)
        // Expansion is most dangerous on short raws (hallucinated content), so the
        // upper bound kicks in early; shrink is legitimate (filler/self-correction
        // collapse), so the lower bound only applies to longer raws.
        if rawWords.count >= 3, ratio > maxLengthRatio {
            return .fail("expansion_ratio_\(String(format: "%.2f", ratio))")
        }
        if rawWords.count >= 6, ratio < minLengthRatio {
            return .fail("shrink_ratio_\(String(format: "%.2f", ratio))")
        }

        let rawSet = Set(rawWords)
        let contained = cleanWords.filter { rawSet.contains($0) }.count
        let containment = Double(contained) / Double(cleanWords.count)
        let trigram = trigramSimilarity(normalize(raw), normalize(cleaned))
        // Reject only when BOTH content signals diverge — cleanup legitimately
        // rewrites number words and punctuation words, hurting each individually.
        if containment < minContainment && trigram < minTrigramSimilarity {
            return .fail("content_divergence_c\(String(format: "%.2f", containment))_t\(String(format: "%.2f", trigram))")
        }
        return .ok
    }

    /// "Do not send it" → "Send it": every other check passes, and the message
    /// says the opposite. Only when the negation is all that went, give or take
    /// a filler: a self-correction ("don't — actually, do send it") takes other
    /// words with it.
    private static func lostNegation(raw: [String], cleaned: [String]) -> Bool {
        let removed = Set(raw).subtracting(cleaned)
        guard !removed.isDisjoint(with: negations) else { return false }
        return removed.isSubset(of: negations.union(negationCompany))
            && Set(cleaned).subtracting(raw).isSubset(of: negationCompany)
    }

    /// Words that negate on their own, in the languages that have such a word.
    /// A contraction arrives in two pieces: "don't" is "don" and "t".
    private static let negations: Set<String> = [
        "not", "never", "no", "cannot", "t", "don", "doesn", "didn", "won", "wouldn", "shouldn", "couldn", "isn", "aren",
        "wasn", "weren", "hasn", "haven", "hadn", "nicht", "kein", "keine", "keinen", "nie", "pas", "jamais",
        "nunca", "jamás", "niet", "geen", "nooit", "non", "não", "не", "никогда",
    ]
    private static let negationCompany: Set<String> = [
        "do", "does", "did", "can", "will", "would", "should", "could", "is", "are", "was", "were", "has", "have", "had",
        "um", "uh", "uhm", "er", "erm", "ah", "hmm",
    ]

    // MARK: - Text plumbing

    private static let answerPattern = try! NSRegularExpression(
        pattern: #"^(sure|okay|certainly|of course|great question|here('s| is)|i can('|no)t|as an ai|i'm (sorry|an ai))\b"#,
        options: [.caseInsensitive]
    )

    /// Lowercased alphanumeric words with spoken numbers normalized to digits so
    /// "three" (raw) matches "3" (cleaned ITN output). Space-less CJK ideographs
    /// and kana are counted individually so inserting punctuation never inflates
    /// word count or breaks containment.
    static func contentWords(of text: String) -> [String] {
        var words: [String] = []
        var current = ""
        for scalar in normalize(text).unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                if isSpacelessScript(scalar) {
                    if !current.isEmpty {
                        words.append(current)
                        current = ""
                    }
                    words.append(String(scalar))
                } else {
                    current.unicodeScalars.append(scalar)
                }
            } else if !current.isEmpty {
                words.append(current)
                current = ""
            }
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    private static func isSpacelessScript(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x309F, // Hiragana
             0x30A0...0x30FF, // Katakana
             0x3400...0x4DBF, // CJK Unified Ideographs Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0x20000...0x2FA1F: // CJK Extensions B–G & Compatibility Supplement
            return true
        default:
            return false
        }
    }

    static func normalize(_ text: String) -> String {
        var s = text.lowercased()
        for (word, digit) in numberWords {
            s = s.replacingOccurrences(of: "\\b\(word)\\b", with: digit, options: .regularExpression)
        }
        return s
    }

    private static let numberWords: [(String, String)] = [
        ("zero", "0"), ("one", "1"), ("two", "2"), ("three", "3"), ("four", "4"),
        ("five", "5"), ("six", "6"), ("seven", "7"), ("eight", "8"), ("nine", "9"),
        ("ten", "10"), ("eleven", "11"), ("twelve", "12"), ("twenty", "20"),
        ("thirty", "30"), ("forty", "40"), ("fifty", "50"), ("hundred", "100"),
    ]

    static func trigramSimilarity(_ a: String, _ b: String) -> Double {
        let ta = trigrams(a), tb = trigrams(b)
        guard !ta.isEmpty, !tb.isEmpty else { return a == b ? 1 : 0 }
        let intersection = ta.intersection(tb).count
        return Double(intersection) / Double(min(ta.count, tb.count))
    }

    private static func trigrams(_ s: String) -> Set<String> {
        let chars = Array(s.filter { !$0.isWhitespace })
        guard chars.count >= 3 else { return chars.isEmpty ? [] : [String(chars)] }
        var set = Set<String>()
        for i in 0...(chars.count - 3) {
            set.insert(String(chars[i...(i + 2)]))
        }
        return set
    }
}
