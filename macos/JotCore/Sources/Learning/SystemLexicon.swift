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

import AppKit

/// The system spelling dictionary as EditLearner's "is this an ordinary word"
/// test. Local: NSSpellChecker answers from the dictionaries on this Mac.
///
/// It is handed lowercased words, so it accepts "meeting" and "claude" but
/// rejects "kubernetes" and "github" — words it only knows capitalised are
/// proper nouns and brands, which are exactly what the dictionary is for.
public enum SystemLexicon {
    /// Bounded main-actor cache so repeated lookups of everyday words across
    /// screen-context scans and edit checks avoid repeated AppleSpell XPC round trips.
    @MainActor
    private static var cache: [String: Bool] = [:]
    private static let maxCacheEntries = 2_048

    /// Real 2-letter English prose words. AppleSpell's English lexicon accepts
    /// common abbreviations ("ui", "pr", "ai", "ml", "db", "os", "ip", "id",
    /// "cd", "tv") in lowercase so it doesn't underline them, which otherwise
    /// blocks learning and casing enforcement for 2-letter acronyms.
    private static let twoLetterEnglishWords: Set<String> = [
        "ad", "ah", "am", "an", "as", "at", "ax", "be", "by", "do", "eh", "ex",
        "go", "ha", "he", "hi", "if", "in", "is", "it", "me", "my", "no", "of",
        "oh", "ok", "on", "or", "ox", "pm", "so", "to", "uh", "um", "up", "us",
        "we", "yo",
    ]

    /// Technical shapes NSSpellChecker splits on punctuation or strips digits
    /// from ("snake_case" → "snake"+"case", "c++" → "c", ".net" → "net",
    /// "2fa" → "fa"). Never ordinary prose words.
    static func isNonProseShape(_ word: String) -> Bool {
        word.contains { $0 == "_" || $0 == "+" || $0 == "#" || $0 == "." || $0.isNumber }
    }

    @MainActor
    private static func preferredSpellLanguages() -> [String] {
        let available = Set(NSSpellChecker.shared.availableLanguages)
        var matched: [String] = []
        for raw in Locale.preferredLanguages {
            let normalized = raw.replacingOccurrences(of: "-", with: "_")
            if available.contains(normalized) {
                if !matched.contains(normalized) { matched.append(normalized) }
            } else if let base = normalized.split(separator: "_").first.map(String.init),
                      available.contains(base),
                      !matched.contains(base) {
                matched.append(base)
            }
        }
        return matched
    }

    @MainActor
    private static func isAccepted(_ word: String, language: String?) -> Bool {
        NSSpellChecker.shared.checkSpelling(
            of: word, startingAt: 0, language: language, wrap: false,
            inSpellDocumentWithTag: 0, wordCount: nil
        ).location == NSNotFound
    }

    public static let isOrdinaryWord: @Sendable (String) -> Bool = { word in
        // The learner runs on the main actor, where NSSpellChecker lives. Off
        // it, answer "ordinary" — which learns nothing — rather than guess.
        guard Thread.isMainThread else { return true }
        let lowered = word.lowercased()
        guard !lowered.isEmpty else { return true }
        if isNonProseShape(lowered) { return false }
        return MainActor.assumeIsolated {
            if let cached = cache[lowered] { return cached }
            let languages = preferredSpellLanguages()
            // Probe AppleSpell health when it reports a word valid: if the XPC
            // spell server is unavailable it returns NSNotFound for everything,
            // and caching that would permanently suppress learning.
            @MainActor func spellServerHealthy(language: String?) -> Bool {
                !isAccepted("zzzzqxj", language: language)
            }
            let ordinary: Bool
            if languages.isEmpty {
                let accepted = isAccepted(lowered, language: nil)
                if accepted, !spellServerHealthy(language: nil) { return true }
                ordinary = accepted
            } else {
                var found = false
                for lang in languages {
                    if lowered.count == 2, lang == "en" || lang.hasPrefix("en_") {
                        if twoLetterEnglishWords.contains(lowered) {
                            found = true
                            break
                        }
                        continue
                    }
                    if isAccepted(lowered, language: lang) {
                        if !spellServerHealthy(language: lang) { return true }
                        found = true
                        break
                    }
                }
                ordinary = found
            }
            if cache.count >= maxCacheEntries { cache.removeAll(keepingCapacity: true) }
            cache[lowered] = ordinary
            return ordinary
        }
    }
}
