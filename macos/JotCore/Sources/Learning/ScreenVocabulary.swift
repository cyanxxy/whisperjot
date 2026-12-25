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

    /// Ranked candidate terms extracted purely off the main actor (no lexicon
    /// queries yet), bounded to `maxLexiconChecks`. Callers on a background
    /// task can run this first, then filter small chunks on the main actor so
    /// NSSpellChecker never stalls a frame.
    public static func rankedCandidates(
        in text: String,
        excluding known: Set<String> = []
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
        for candidate in ranked {
            guard out.count < maxLexiconChecks else { break }
            guard !known.contains(candidate.term.lowercased()) else { continue }
            // A plain lowercase word seen once is as likely a typo as a term.
            guard candidate.isShaped || candidate.count >= 2 else { continue }
            out.append(candidate.term)
        }
        return out
    }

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
        var out: [String] = []
        for candidate in rankedCandidates(in: text, excluding: known) {
            guard out.count < limit else { break }
            guard isTechnicalIdentifier(candidate) || !learner.isOrdinary(candidate) else { continue }
            out.append(candidate)
        }
        return out
    }

    /// End-to-end screen-hint collection for a live dictation when "Use words on
    /// screen" is enabled. Reading, scrubbing and ranking run off the main actor;
    /// lexicon lookups run in small main-actor chunks so `NSSpellChecker` never
    /// stalls recording frames or pill animations.
    public static func collectTerms(for context: DictationContext) async -> [String] {
        guard SettingsStore().useScreenContext, let pid = context.targetPID,
              let text = await ScreenTextReader().read(pid: pid) else { return [] }
        let known = Set(DictionaryStore().vocabulary().map { $0.lowercased() })
        let candidates = rankedCandidates(in: text, excluding: known)
        guard !candidates.isEmpty else { return [] }

        let chunkSize = 16
        var terms: [String] = []
        var index = 0
        while index < candidates.count, terms.count < maxTerms, !Task.isCancelled {
            let end = min(index + chunkSize, candidates.count)
            let batch = Array(candidates[index..<end])
            let remaining = maxTerms - terms.count
            let accepted = await MainActor.run { () -> [String] in
                let learner = EditLearner(isOrdinaryWord: SystemLexicon.isOrdinaryWord)
                var out: [String] = []
                for candidate in batch {
                    guard out.count < remaining else { break }
                    if isTechnicalIdentifier(candidate) || !learner.isOrdinary(candidate) { out.append(candidate) }
                }
                return out
            }
            terms.append(contentsOf: accepted)
            index = end
            if index < candidates.count, terms.count < maxTerms {
                await Task.yield()
            }
        }
        Log.learning.info("screen hints: \(terms.count) from \(context.targetAppBundleID ?? "unknown app", privacy: .public)")
        return terms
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

    /// Mixed-case ("camelCase", "iPhone", "EditLearner") or underscore
    /// ("snake_case", "sanitized_vocabulary") tokens are technical identifiers
    /// or brands and must never be dropped by an ordinary-word spell checker.
    static func isTechnicalIdentifier(_ term: String) -> Bool {
        term.contains("_") || DictionaryEntry.casingByShape(term)
    }

    /// Words worth considering, in order. Dotted names split into their parts
    /// so "DictationController.swift" offers "DictationController".
    static func tokens(in text: String) -> [String] {
        EditLearner.words(in: text)
            .flatMap { $0.text.split(separator: ".").map(String.init) }
            .filter(isCandidate)
    }

    /// 3–40 characters, starts with a letter, and does not look like a key,
    /// token, hash or ID: those never belong in a transcription request.
    static func isCandidate(_ token: String) -> Bool {
        guard (3...40).contains(token.count), let first = token.first, first.isLetter else { return false }
        let digits = token.filter(\.isNumber).count
        if digits > 0, token.count >= 12 || digits * 3 > token.count { return false }
        let lowered = token.lowercased()
        if secretPrefixes.contains(where: { lowered.hasPrefix($0) }) { return false }
        if looksLikeHighEntropySecret(token) { return false }
        return true
    }

    /// Known secret/token prefixes that may contain zero digits (e.g. base64
    /// JWT headers, OpenAI/Anthropic/GitHub/Slack/Google/AWS prefixes).
    private static let secretPrefixes: [String] = [
        "sk-", "pk-", "rk-", "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_",
        "xoxb-", "xoxp-", "xoxa-", "xoxr-", "akia", "asia", "aiza", "glpat-",
        "npm_", "pypi-", "eyj",
    ]

    /// Catches random mixed-case tokens with zero digits (e.g. base64/alpha
    /// API tokens) while sparing normal PascalCase/camelCase identifiers like
    /// `EditLearningCoordinator` or `AXUIElementCopyAttributeValue`.
    private static func looksLikeHighEntropySecret(_ token: String) -> Bool {
        guard token.count >= 16 else { return false }
        let letters = token.filter(\.isLetter)
        guard letters.count >= 16 else { return false }
        var transitions = 0
        var prevUpper: Bool?
        var lowerRuns = 0
        var lowerLetters = 0
        var inLower = false
        for char in letters {
            let isUpper = char.isUppercase
            if let prev = prevUpper, prev != isUpper { transitions += 1 }
            prevUpper = isUpper
            if !isUpper {
                lowerLetters += 1
                if !inLower {
                    lowerRuns += 1
                    inLower = true
                }
            } else {
                inLower = false
            }
        }
        guard transitions >= 8, lowerRuns > 0 else { return false }
        // Real identifiers consist of multi-letter words (avg lower run ≥ 3);
        // random mixed-case strings alternate case every 1–2 characters.
        return Double(lowerLetters) / Double(lowerRuns) < 2.5
    }

    /// URLs, bare domains, email addresses, and values of secret-looking
    /// assignments/headers never become hints, nor their pieces.
    static func scrubbed(_ text: String) -> String {
        let chunks = text.split(whereSeparator: \.isWhitespace).map(String.init)
        var kept: [String] = []
        var skipNext = false
        for chunk in chunks {
            if skipNext {
                // "Authorization: Bearer <token>" has a scheme word between
                // the header name and the secret value; keep skipping past it.
                let lowered = chunk.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "\"'([<"))
                skipNext = lowered == "bearer" || lowered == "basic"
                continue
            }
            if chunk.contains("://") || chunk.contains("@")
                || chunk.lowercased().hasPrefix("www.")
                || looksLikeBareDomain(chunk) {
                continue
            }
            // Secret header or keyword followed by its value ("Bearer xyz",
            // "Authorization: ...", "password: ...").
            if introducesSecretValue(chunk) {
                skipNext = true
                continue
            }
            // KEY=VALUE: keep the key name (e.g. GEMINI_API_KEY) when it names
            // a secret, and drop the value completely — even if it has no digits.
            if let eq = chunk.firstIndex(of: "=") {
                let key = String(chunk[..<eq])
                if namesSecret(key) {
                    if !key.isEmpty { kept.append(key) }
                    continue
                }
            }
            kept.append(chunk)
        }
        return kept.joined(separator: " ")
    }

    private static let secretNameParts: [String] = [
        "key", "token", "secret", "pass", "pwd", "auth", "cred", "private",
        "cookie", "bearer", "session", "jwt", "signing",
    ]

    private static func namesSecret(_ key: String) -> Bool {
        let lowered = key.lowercased()
        return secretNameParts.contains { lowered.contains($0) }
    }

    private static func introducesSecretValue(_ chunk: String) -> Bool {
        let lowered = chunk.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "\"'([<"))
        if lowered == "bearer" || lowered == "basic" { return true }
        if lowered.hasSuffix(":") {
            let name = String(lowered.dropLast())
            return namesSecret(name)
        }
        return false
    }

    private static let webTLDs: Set<String> = [
        "com", "org", "net", "io", "ai", "dev", "co", "gov", "edu", "me",
        "xyz", "gg", "tv", "uk", "de", "fr", "jp", "ca", "au", "cloud",
        "site", "info", "biz", "us", "eu", "ch", "nl", "se",
    ]

    private static func looksLikeBareDomain(_ chunk: String) -> Bool {
        let trimmed = chunk.trimmingCharacters(in: CharacterSet(charactersIn: "()[]<>\"',;"))
        guard !trimmed.isEmpty else { return false }
        // Isolate the host portion before any path, query, fragment or port.
        let hostEnd = trimmed.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" || $0 == ":" }) ?? trimmed.endIndex
        let host = String(trimmed[..<hostEnd]).lowercased()
        if host == "localhost", hostEnd < trimmed.endIndex, trimmed[hostEnd] == ":" {
            return true
        }
        // Strip a single trailing sentence period only if there was no path.
        let cleanHost = hostEnd == trimmed.endIndex && host.hasSuffix(".") ? String(host.dropLast()) : host
        let labels = cleanHost.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, let tld = labels.last else { return false }
        guard webTLDs.contains(String(tld)) else { return false }
        return labels.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } }
    }
}
