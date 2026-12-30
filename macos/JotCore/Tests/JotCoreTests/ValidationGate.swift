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
        let original = meaningTokens(raw)
        let proposed = meaningTokens(cleaned)
        if changedNegation(original, proposed, source: raw) { return .fail("negation_lost") }

        guard !rawWords.isEmpty else {
            return proposed.contains(where: isNumber) ? .fail("quantity_changed") : .ok
        }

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
        let amounts = quantities(proposed, corrections: false)
        if quantities(original, corrections: false) != amounts && quantities(original, corrections: true) != amounts,
           meaningTokens(cleaned, matchingCommandsIn: original) != original {
            return .fail("quantity_changed")
        }
        return .ok
    }

    // Keep an ordered token stream for the two things similarity cannot
    // guarantee. Content words alone erase the sign, currency and decimal.
    // Foundation NSRegularExpression / ICU regexp syntax, checked 2026-12-30.
    private static let tokenPattern = try? NSRegularExpression(
        pattern: #"[\p{L}\p{M}]+(?:'[tT]\b)?|\d+(?:[.,:٫٬/]\d+)*|[.,]\d+|[+±−%‰٪°/²³\p{Sc}-]|[.,?]|\r?\n(?:\r?\n)?"#
    )
    private static let digits = Dictionary(uniqueKeysWithValues: numberWords + [
        ("twee", "2"), ("drie", "3"), ("quatorze", "14"), ("dos", "2"), ("دو", "۲")
    ])
    private static let negations: Set<String> = [
        "not", "never", "no", "nicht", "kein", "keine", "keinen", "nie", "pas", "jamais",
        "nunca", "jamás", "niet", "geen", "nooit", "non", "não", "не", "никогда",
    ]
    private static let fillers: Set<String> = ["um", "uh", "uhm", "er", "erm", "ah", "hmm"]
    private static let weekdays: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"
    ]
    private static let punctuation: [String: [String]] = [
        ".": ["period"], ",": ["comma"], "?": ["question", "mark"],
        "\n": ["new", "line"], "\n\n": ["new", "paragraph"]
    ]

    private static func meaningTokens(_ text: String, matchingCommandsIn raw: [String] = []) -> [String] {
        let source = text.replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "\r\n", with: "\n")
        let matches = tokenPattern?.matches(in: source, range: NSRange(source.startIndex..., in: source)) ?? []
        let originals = matches.compactMap { Range($0.range, in: source).map { String(source[$0]) } }
        let words = originals.map { $0.lowercased() }
        var result: [String] = []
        var i = 0
        while i < words.count {
            let word = words[i]
            i += 1
            // A spoken command can look like a unit. On a quantity mismatch,
            // expand only the corresponding mark and require an exact replay.
            if let command = punctuation[word] {
                if let previous = result.last, isNumber(previous), raw.dropFirst(result.count).starts(with: command) {
                    result += command
                }
                continue
            }
            if fillers.contains(word) { continue }
            if word == "cannot" || word.hasSuffix("n't") {
                let stem = word == "cannot" ? "can" : String(word.dropLast(3))
                result.append(stem == "ca" ? "can" : stem == "wo" ? "will" : stem)
                result.append("not")
            } else if let value = digits[word] {
                let next = i < words.count && words[i] == "-" ? i + 1 : i
                if value.count == 2, value != "10", value.last == "0",
                   next < words.count, let units = digits[words[next]], units.count == 1, units != "0" {
                    result.append(String(value.prefix(1)) + units)
                    i = next + 1
                } else if i + 1 < words.count, let minutes = digits[words[i]], minutes.count == 2,
                          ["am", "pm"].contains(words[i + 1]) {
                    result.append(value + ":" + minutes)
                    i += 1
                } else {
                    result.append(value)
                }
            } else if let previous = result.last, isNumber(previous) || previous == "°" || previous == "/",
                      word.count <= 3, word != "am", word != "pm", !negations.contains(word) {
                // Unit symbols are case-sensitive (mW and MW).
                result.append(originals[i - 1])
            } else {
                result.append(word)
            }
        }
        return result
    }

    private static func isNumber(_ word: String) -> Bool {
        word.unicodeScalars.last?.properties.generalCategory == .decimalNumber
    }

    // Treat the following word as a possible unit, including unfamiliar
    // ones. A correction can retire only the amount it immediately replaces.
    private static func quantities(_ words: [String], corrections: Bool) -> [String] {
        var result: [String] = []
        var last: Int?
        for i in words.indices where isNumber(words[i]) {
            var start = i
            while start > 0, isPrefix(words[start - 1]) { start -= 1 }
            if corrections, let last, start - last <= 6 {
                var between = words[(last + 1)..<start]
                // A repeated unit can precede the correction ("2 kg, actually 3 kg").
                if i + 1 < words.count, between.first == words[i + 1] {
                    between = between.dropFirst()
                    if between.suffix(3).elementsEqual(["nee", "sorry", "om"]) { between = between.suffix(3) }
                }
                if ["actually", "actually no", "actually no number", "no wait", "no sorry", "i mean",
                    "scratch that", "nee sorry om"].contains(between.joined(separator: " ")) {
                    result.removeLast()
                }
            }
            var end = i + 1
            if end < words.count, ["%", "‰", "٪", "°"].contains(words[end]) { end += 1 }
            if end < words.count, !isNumber(words[end]) { end += 1 }
            if end < words.count, ["²", "³"].contains(words[end]) { end += 1 }
            if end + 1 < words.count, words[end] == "/" { end += 2 }
            result.append(words[start..<end].joined(separator: " "))
            last = i
        }
        return result
    }

    private static func isPrefix(_ word: String) -> Bool {
        ["+", "-", "−", "±", "minus", "plus", "negative", "positive", "usd", "eur", "gbp"].contains(word)
            || word.unicodeScalars.first?.properties.generalCategory == .currencySymbol
    }

    private static func changedNegation(_ raw: [String], _ cleaned: [String], source: String) -> Bool {
        guard raw.contains(where: negations.contains) || cleaned.contains(where: negations.contains) else { return false }
        if raw == cleaned { return false }
        // "Don't call him, actually do call him": require a restatement
        // of the same words, so an unrelated "actually" cannot excuse a loss.
        if let i = raw.firstIndex(of: "actually"), raw.dropFirst(i + 1).elementsEqual(cleaned),
           raw[..<i].filter({ $0 != "not" }) == cleaned, raw[..<i].filter({ $0 == "not" }).count == 1 {
            return false
        }
        // A correction marker's "no" is not a negated clause. Otherwise
        // compare the surrounding words too: even one "not" can move.
        if cleaned.contains(where: negations.contains) { return true }
        for i in raw.indices where negations.contains(raw[i]) {
            guard raw[i] == "no", i > 0, i + 1 < raw.count else { return true }
            if raw[i + 1] == "sorry", i + 2 < raw.count {
                // Only collapse "Monday, no sorry, Tuesday" or two numbers
                // in one clause. A separate apology cannot reverse an answer.
                let old = raw[i - 1], new = raw[i + 2]
                let sameKind = (weekdays.contains(old) && weekdays.contains(new)) || (isNumber(old) && isNumber(new))
                let marker = #"[\p{L}\d][ \t,]+no[ \t,]+sorry[ \t,]+[\p{L}\d]"#
                return !sameKind || source.range(of: marker, options: [.regularExpression, .caseInsensitive]) == nil
                    || !raw[..<(i - 1)].elementsEqual(cleaned.prefix(i - 1))
                    || !raw[(i + 2)...].elementsEqual(cleaned.dropFirst(i - 1))
            }
            if raw[i + 1] == "wait", isNumber(raw[i - 1]), i + 2 < raw.count, isNumber(raw[i + 2]) { continue }
            if raw[i - 1] == "actually", i >= 2, isNumber(raw[i - 2]),
               isNumber(raw[i + 1]) || raw[i + 1] == "number" { continue }
            return true
        }
        return false
    }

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
        ("ten", "10"), ("eleven", "11"), ("twelve", "12"), ("thirteen", "13"),
        ("fourteen", "14"), ("fifteen", "15"), ("sixteen", "16"), ("seventeen", "17"),
        ("eighteen", "18"), ("nineteen", "19"), ("twenty", "20"), ("thirty", "30"),
        ("forty", "40"), ("fifty", "50"), ("sixty", "60"), ("seventy", "70"),
        ("eighty", "80"), ("ninety", "90"), ("hundred", "100"),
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
