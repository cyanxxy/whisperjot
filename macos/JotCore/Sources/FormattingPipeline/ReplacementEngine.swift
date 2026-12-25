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

/// Deterministic post-model replacement layer (§3.7): the dictionary's guarantee.
/// The cleanup prompt *suggests* spellings to the model; this layer *enforces* the
/// explicit wrong→right rules afterward. Word-boundary, case-preserving
/// (ALL-CAPS / Title / lower propagation).
///
/// One pass over the text, every rule at once. Applying rules one after
/// another let a later rule rewrite an earlier rule's output ("the
/// replacement was itself a wrong form"), so the result depended on how many
/// rules there were rather than on what was said. Replaced text is never
/// looked at again; at each position the longest wrong form wins, and of two
/// rules with the same wrong form the first one given wins — the Dictionary
/// hands them over in priority order.
public enum ReplacementEngine {
    public struct Rule: Codable, Equatable, Sendable {
        public var wrong: String
        public var right: String

        public init(wrong: String, right: String) {
            self.wrong = wrong
            self.right = right
        }
    }

    public static func apply(_ rules: [Rule], to text: String) -> String {
        let candidates = possibleMatches(ordered(rules), in: text)
        guard !candidates.isEmpty else { return text }
        // One capture group per rule, so a match names its rule exactly —
        // looking it up by the matched text would depend on case folding.
        // Lookarounds instead of \b: word boundaries silently never match when the
        // wrong form starts/ends with punctuation ("e.g.", "c++") (audit L21).
        let alternatives = candidates
            .map { "(\(NSRegularExpression.escapedPattern(for: $0.wrong)))" }
            .joined(separator: "|")
        let pattern = "(?<![\\w])(?:\(alternatives))(?![\\w])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            // Never seen, but the Dictionary's guarantee must not hang on one
            // pattern: rule by rule loses the single pass, not the corrections.
            Log.transcription.error("Dictionary rules did not compile as one pattern — applying them one at a time")
            return candidates.reduce(text) { applyAlone($1, to: $0) }
        }
        var result = ""
        var cursor = text.startIndex
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text),
                  let group = (1...candidates.count).first(where: { match.range(at: $0).location != NSNotFound })
            else { continue }
            let rule = candidates[group - 1]
            result += text[cursor..<range.lowerBound]
            result += propagateCase(from: String(text[range]), to: rule.right, wrong: rule.wrong)
            cursor = range.upperBound
        }
        result += text[cursor...]
        return result
    }

    /// One rule on its own: the fallback when the combined pattern will not
    /// compile.
    private static func applyAlone(_ rule: Rule, to text: String) -> String {
        let pattern = "(?<![\\w])\(NSRegularExpression.escapedPattern(for: rule.wrong))(?![\\w])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return text }
        var result = text
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            result.replaceSubrange(range, with: propagateCase(from: String(result[range]), to: rule.right, wrong: rule.wrong))
        }
        return result
    }

    /// The rules that could match `text` at all, in the order given.
    ///
    /// ICU tries every alternative at every position, so a 2,000-rule pattern
    /// cost about half a second a dictation, and a substring search per rule
    /// was slower still. A match sits on word boundaries, so its first run of
    /// word characters is a whole word of the text: a rule whose first word
    /// is nowhere in the text cannot match. The test is looser than the
    /// regex's — folding is full case folding, and String equality allows
    /// canonical equivalence — so it may keep a rule that then does not
    /// match, never drop one that would. A wrong form that starts with
    /// punctuation ("(x)") is always kept.
    private static let wordRegex = try? NSRegularExpression(pattern: "\\w+")

    static func possibleMatches(_ rules: [Rule], in text: String) -> [Rule] {
        guard !rules.isEmpty, let word = wordRegex else { return rules }
        func fold(_ string: String) -> String { string.folding(options: [.caseInsensitive], locale: nil) }
        let words = Set(word.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text).map { fold(String(text[$0])) }
        })
        return rules.filter { rule in
            guard let first = word.firstMatch(in: rule.wrong, range: NSRange(rule.wrong.startIndex..., in: rule.wrong)),
                  first.range.location == 0,
                  let range = Range(first.range, in: rule.wrong)
            else { return true }
            return words.contains(fold(String(rule.wrong[range])))
        }
    }

    /// The order the pattern tries rules in: longest wrong form first, so
    /// "gemini api" wins over "gemini" where both match; ties and duplicates
    /// keep the order given. Lengths are UTF-16, the unit the C# port
    /// measures in, so both apps try the same rules in the same order.
    static func ordered(_ rules: [Rule]) -> [Rule] {
        var seen = Set<String>()
        return rules
            .filter { !$0.wrong.isEmpty && seen.insert($0.wrong.lowercased()).inserted }
            .enumerated()
            .sorted {
                let lhs = $0.element.wrong.utf16.count
                let rhs = $1.element.wrong.utf16.count
                return lhs != rhs ? lhs > rhs : $0.offset < $1.offset
            }
            .map(\.element)
    }

    /// "KUBERNETES"→"GRPC" stays caps; "Kubernetes"→"GRPC"… follows the rule's
    /// canonical casing unless the match was ALL-CAPS or the rule carries
    /// EXPLICIT casing. A rule is explicitly cased when its right side contains
    /// uppercase (gRPC, iPhone) — or when its WRONG side does ("NPM"→"npm" is a
    /// deliberate lowercase rule; ALL-CAPS propagation would silently undo it).
    static func propagateCase(from original: String, to replacement: String, wrong: String = "") -> String {
        let hasExplicitCasing = replacement.contains(where: \.isUppercase)
            || wrong.contains(where: \.isUppercase)
            || (!wrong.isEmpty && wrong.lowercased() == replacement.lowercased())
        if hasExplicitCasing {
            return replacement // dictionary term carries its own casing (gRPC, iPhone)
        }
        // Digits and scripts without case ("24/7", Arabic, Chinese) equal their
        // own uppercase form too, so ALL-CAPS needs an actual capital.
        if original.contains(where: \.isUppercase), original == original.uppercased(), original.count > 1 {
            return replacement.uppercased()
        }
        if original.first?.isUppercase == true {
            return replacement.prefix(1).uppercased() + replacement.dropFirst()
        }
        return replacement
    }
}
