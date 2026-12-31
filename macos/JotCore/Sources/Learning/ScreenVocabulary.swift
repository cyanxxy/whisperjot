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
/// Recognizable credentials, links and addresses are filtered before
/// ranking. A clipped excerpt may lack the label that identifies a secret.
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
        Log.learning.info("screen hints: \(terms.count)")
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

    /// Remove labeled values before tokenization can split them into
    /// plausible hints. Only an actual field opens a quoted value. The
    /// visible range can start mid-quote or contain ordinary apostrophes.
    static func scrubbed(_ text: String) -> String {
        var rest = text[...]
        var kept = ""
        var quotes = QuotePositions()
        while !rest.isEmpty {
            let name = rest.prefix(while: nameCharacter)
            guard !name.isEmpty else {
                if let tail = afterQuotedField(rest, in: text, quotes: &quotes) {
                    rest = tail
                    kept.append(" ")
                } else {
                    kept.append(rest.removeFirst())
                }
                continue
            }
            rest = rest[name.endIndex...]
            let afterName = rest.drop(while: closesLabel)
            if namesSecret(String(name)), let field = credentialField(rest) {
                if field.keepName { kept += name }
                rest = field.tail
                kept.append(" ")
            } else if isAuthScheme(name), afterName.first?.isWhitespace == true {
                rest = afterName
                discardValue(from: &rest, acrossLines: true)
                kept.append(" ")
            } else {
                kept += name
            }
        }
        return kept.split(whereSeparator: \.isWhitespace).map(String.init).filter {
            !$0.contains("://") && !$0.contains("@") && !$0.lowercased().hasPrefix("www.") && !looksLikeBareDomain($0)
        }.joined(separator: " ")
    }

    private static func closesLabel(_ character: Character) -> Bool {
        "\"'\\`*])}".contains(character)
    }

    private static func horizontal(_ c: Character) -> Bool { c.isWhitespace && !c.isNewline }

    private static func nameCharacter(_ c: Character) -> Bool { c.isLetter || c.isNumber || "_.-".contains(c) }

    // At most four delimiters. Keep the cursor local to this excerpt so
    // repeated labels do not each have to rescan a 6,000-unit line.
    private typealias QuotePositions = [Substring: (next: String.Index, open: Bool)]

    /// Read a whole label from its opener, including spaces in "API key: ".
    /// An unmatched quote consumes nothing. Only an explicit argument
    /// separator allows a closed label to own a value on the next line.
    private static func afterQuotedField(_ input: Substring, in text: String, quotes: inout QuotePositions) -> Substring? {
        let delimiter = input.prefix(input.hasPrefix("\\\"") ? 2 : 1)
        guard let quote = delimiter.last, isQuote(quote) else { return nil }
        let body = input[delimiter.endIndex...]
        let before = text[..<input.startIndex]
        // The apostrophe in "user's token" cannot start a label.
        if isApostrophe(quote, between: before.last, and: body.first) { return nil }
        let name = body.prefix { nameCharacter($0) || horizontal($0) || $0 == "*" }
        guard namesSecret(String(name)) else { return nil }
        var tail = body[name.endIndex...]
        let colonInside = tail.first == ":"
        if colonInside { tail = tail.dropFirst().drop(while: horizontal) }
        guard tail.hasPrefix(delimiter) else { return nil }
        if body.first?.isWhitespace == true, !canOpenPaddedLabel(delimiter, after: before, quotes: &quotes) { return nil }
        let afterQuote = tail.dropFirst(delimiter.count)
        tail = afterQuote.drop(while: horizontal)
        if !colonInside {
            return tail.first == ":" ? credentialField(tail)?.tail : nil
        }
        let separated = tail.first == "," || tail.first == ":"
        if separated { tail = tail.dropFirst().drop(while: \.isWhitespace) }
        if let next = tail.first, !next.isNewline, !")}];".contains(next) {
            // Bare arguments need a separator or a gap. With neither,
            // leave the opening quote of the value to credentialField.
            if !separated, !isQuote(next), !tail.hasPrefix("\\\""), afterQuote.startIndex == tail.startIndex {
                return nil
            }
            discardValue(from: &tail, acrossLines: false, argument: separated)
        }
        return tail
    }

    /// In note="done " token:"several words" the middle quotes belong
    /// to two values. Look back only for a padded label, on this line.
    /// Never skip the contents of an ordinary string or an unmatched quote.
    private static func canOpenPaddedLabel(
        _ delimiter: Substring, after prefix: Substring, quotes: inout QuotePositions
    ) -> Bool {
        guard let prior = prefix.last, !prior.isNewline else { return true }
        guard horizontal(prior) || "([{,:=".contains(prior) else { return false }
        // Punctuation can be part of the previous value too. Pair earlier
        // delimiters on this line without counting apostrophes inside words.
        let (start, wasOpen) = quotes[delimiter] ?? (prefix.startIndex, false)
        var open = wasOpen
        var slashes = 0
        for i in prefix[start...].indices {
            let c = prefix[i]
            if c.isNewline {
                open = false
            } else if c == delimiter.last {
                let apostrophe = isApostrophe(c, between: prefix[..<i].last, and: prefix[prefix.index(after: i)...].first)
                if !apostrophe, isDelimiter(after: slashes, escaped: delimiter.count == 2) { open.toggle() }
            }
            slashes = c == "\\" ? slashes + 1 : 0
        }
        quotes[delimiter] = (prefix.endIndex, open)
        return !open
    }

    private static func isApostrophe(_ c: Character, between left: Character?, and right: Character?) -> Bool {
        guard c == "'", let left, let right else { return false }
        return (left.isLetter || left.isNumber) && (right.isLetter || right.isNumber)
    }

    /// A secret can be named by the container or by the subscript.
    /// Only look ahead on this line. Never consume a type annotation or
    /// part of a compound operator as though it were the entire value.
    private static func credentialField(_ suffix: Substring) -> (tail: Substring, keepName: Bool)? {
        var marker = suffix.drop { closesLabel($0) || horizontal($0) }
        while marker.first == "[" {
            let label = marker.prefix { $0 != "]" && !$0.isNewline }
            guard marker[label.endIndex...].first == "]" else { return nil }
            marker = marker[label.endIndex...].drop { closesLabel($0) || horizontal($0) }
        }
        let colon = marker.first == ":"
        if colon {
            var value = marker.dropFirst()
            // In Markdown the colon can be inside or outside the emphasis.
            let unwrapped = value.drop { "*])}".contains($0) }
            if unwrapped.first?.isWhitespace == true { value = unwrapped }
            guard let assignment = typedAssignment(in: value) else {
                discardValue(from: &value, acrossLines: true)
                return (value, false)
            }
            marker = assignment
        } else if marker.first == "+" || marker.first == "!" {
            marker = marker.dropFirst()
        }
        guard marker.first == "=" else { return nil }
        var value = marker.drop { $0 == "=" || $0 == ">" }
        discardValue(from: &value, acrossLines: false)
        return (value, !colon)
    }

    /// Look for an assignment after a type, without crossing into the
    /// next field in a header such as "token: secret project=SafeName".
    private static func typedAssignment(in input: Substring) -> Substring? {
        var rest = input
        var closing: [Character] = []
        var expectsName = true
        while let c = rest.first, !c.isNewline {
            if c.isLetter || c == "_" {
                guard expectsName || !closing.isEmpty else { return nil }
                let word = rest.prefix { $0.isLetter || $0.isNumber || "_.".contains($0) }
                guard !isAuthScheme(word) else { return nil }
                expectsName = ["any", "some", "readonly", "inout", "const"].contains(String(word))
                rest = rest[word.endIndex...]
                continue
            }
            if rest.hasPrefix("->") {
                expectsName = true
                rest = rest.dropFirst(2)
                continue
            }
            switch c {
            case "=": return closing.isEmpty ? rest : nil
            case "|", "&": expectsName = true
            case "(": closing.append(")")
            case "[": closing.append("]")
            case "<": closing.append(">")
            case ")", "]", ">":
                guard closing.popLast() == c else { return nil }
                expectsName = false
            case ",", ":": guard !closing.isEmpty else { return nil }
            case "?", "!": break
            default: guard c.isWhitespace else { return nil }
            }
            rest = rest.dropFirst()
        }
        return nil
    }

    // Swift Character.isNewline includes CRLF and Unicode line separators
    // (Apple reference, 2026-12-31). A blank .env assignment ends here,
    // while a wrapped Authorization header still owns the next value.
    private static func discardValue(from rest: inout Substring, acrossLines: Bool, argument: Bool = false) {
        rest = rest.drop { $0.isWhitespace && (acrossLines || !$0.isNewline) }
        while let first = rest.first, !first.isNewline {
            let value = takeValue(from: &rest, argument: argument)
            guard isAuthScheme(value), rest.first?.isWhitespace == true else { return }
            rest = rest.drop(while: \.isWhitespace)
        }
    }

    private static func isQuote(_ c: Character) -> Bool { "\"'`".contains(c) }

    // Shell-quoted JSON doubles the backslashes and adds one for the
    // delimiter. Three slashes introduce an embedded quote, one ends it.
    private static func isDelimiter(after slashes: Int, escaped: Bool) -> Bool {
        escaped ? slashes % 4 == 1 : slashes % 2 == 0
    }

    private static func takeValue(from rest: inout Substring, argument: Bool) -> Substring {
        let escaped = rest.hasPrefix("\\\"")
        if escaped { rest = rest.dropFirst() }
        guard let quote = rest.first, isQuote(quote) else {
            let value = rest.prefix { !$0.isWhitespace && !(argument && $0 == ",") }
            // A compact object may have no space after a JSON literal.
            if let comma = value.firstIndex(of: ",") {
                let literal = value[..<comma]
                let next = value[comma...].dropFirst()
                if next.first == "\"" || next.hasPrefix("\\\""),
                   ["true", "false", "null"].contains(String(literal)) || Double(literal)?.isFinite == true {
                    rest = rest[comma...]
                    return literal
                }
            }
            rest = rest[value.endIndex...]
            return value
        }
        rest = rest.dropFirst()
        let start = rest
        var slashes = 0
        while let next = rest.first, !next.isNewline {
            if next == quote, isDelimiter(after: slashes, escaped: escaped) {
                let value = start[..<rest.startIndex]
                rest = rest.dropFirst()
                return escaped ? value.dropLast() : value
            }
            slashes = next == "\\" ? slashes + 1 : 0
            rest = rest.dropFirst()
        }
        return ""
    }

    private static func isAuthScheme(_ word: Substring) -> Bool {
        let lower = word.lowercased()
        return lower == "bearer" || lower == "basic"
    }

    private static let secretNameParts: [String] = [
        "key", "token", "secret", "pass", "pwd", "auth", "cred", "private",
        "cookie", "bearer", "session", "jwt", "signing",
    ]

    private static func namesSecret(_ key: String) -> Bool {
        let lowered = key.lowercased()
        return secretNameParts.contains { lowered.contains($0) }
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
