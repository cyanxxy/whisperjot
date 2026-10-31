// Copyright 2026 Mansour Damanpak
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
@testable import JotCore

/// The cleanup eval corpus in `shared/eval/cleanup.json`: what good cleanup
/// looks like, as data.
///
/// This is NOT a shared vector. A vector is generated from the Swift code and
/// pins whatever it currently does, bugs included. These cases are authored by
/// hand and assert what the product *should* produce, so they can legitimately
/// fail — that is the point. Two suites read them:
///
/// - `CleanupEvalTests` (always runs, offline): the corpus is self-consistent,
///   `ValidationGate` accepts every reference, and rejects every known-bad
///   output. The gate is what stands between a good cleanup and the user, so a
///   gate that rejects correct output is a silent product failure — in that
///   case the dictation falls back to the raw transcript and nobody is told.
/// - `CleanupEvalProbeTests` (opt-in, hits the live API): the real model's
///   output scored against the same expectations.
enum CleanupEval {

    // MARK: - Corpus

    struct Corpus: Decodable {
        var version: Int
        var cases: [Case]
        var mustReject: [Rejection]
    }

    struct Case: Decodable {
        var id: String
        var category: String
        /// BCP-47-ish tag, for reporting and for the non-English cases.
        var language: String
        /// A `PromptV1.ToneCategory` raw value, not a bundle id: the corpus has
        /// to mean the same thing on Windows, where tone comes from a process
        /// name instead.
        var tone: String
        var raw: String
        /// A known-good cleanup, authored by hand. The offline suite requires
        /// the gate to accept it; the live suite never compares against it
        /// directly (models word things differently and that is fine).
        var reference: String
        var contains: [String]
        var absent: [String]
        var pattern: String?
        var absentPattern: String?
        var maxWords: Int?
        /// Unicode script the output must stay in, for languages where a
        /// translation would not show up as a changed word (e.g. `Arabic`).
        var script: String?
        /// Set when the case documents something the prompt does not promise
        /// yet. Reported, never counted as a regression.
        var knownGap: String?

        var toneCategory: PromptV1.ToneCategory? { PromptV1.ToneCategory(rawValue: tone) }
    }

    struct Rejection: Decodable {
        var id: String
        var raw: String
        var cleaned: String
        /// Matched as a prefix, so the gate can keep appending measured numbers
        /// to its reason codes without breaking the corpus.
        var reasonPrefix: String
    }

    static let corpus: Corpus = {
        do {
            return try JSONDecoder().decode(Corpus.self, from: Data(contentsOf: url))
        } catch {
            preconditionFailure("shared/eval/cleanup.json could not be read: \(error)")
        }
    }()

    static let url: URL = {
        var dir = URL(fileURLWithPath: #filePath)
        while dir.pathComponents.count > 1 {
            dir.deleteLastPathComponent()
            let candidate = dir.appendingPathComponent("shared/eval/cleanup.json")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        preconditionFailure("shared/eval/cleanup.json not found above \(#filePath)")
    }()

    // MARK: - Scoring

    /// Every way `output` fails `expectation`. Empty means it passed.
    ///
    /// Returning all of them, rather than the first, is deliberate: a failing
    /// eval case should say everything that is wrong with the output in one
    /// line, so a prompt change can be judged without a second run.
    static func failures(of output: String, for expectation: Case) -> [String] {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return ["empty output"] }
        var problems: [String] = []

        for term in expectation.contains where !contains(term, in: text) {
            problems.append("missing \"\(term)\"")
        }
        for term in expectation.absent where contains(term, in: text) {
            problems.append("should not contain \"\(term)\"")
        }
        if let pattern = expectation.pattern, !matches(pattern, text) {
            problems.append("does not match /\(pattern)/")
        }
        if let pattern = expectation.absentPattern, matches(pattern, text) {
            problems.append("should not match /\(pattern)/")
        }
        if let max = expectation.maxWords {
            let count = text.split(whereSeparator: \.isWhitespace).count
            if count > max { problems.append("\(count) words, expected at most \(max)") }
        }
        if let script = expectation.script, let share = letterShare(ofScript: script, in: text) {
            // A translation replaces the letters wholesale, so a simple majority
            // separates "cleaned Persian" from "English with a stray word".
            if share < 0.5 {
                problems.append("only \(Int(share * 100))% of letters are \(script)")
            }
        }
        return problems
    }

    // MARK: - Matching

    /// Word-boundary, case-insensitive. Substring matching would make `absent:
    /// ["um"]` fire on "number", which is how a filler guard becomes a liar.
    static func contains(_ term: String, in text: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: term)
        let lead = term.first.map(isWordCharacter) == true ? "\\b" : ""
        let trail = term.last.map(isWordCharacter) == true ? "\\b" : ""
        return matches(lead + escaped + trail, text)
    }

    static func matches(_ pattern: String, _ text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return false
        }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character == "_" || character.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0)
        }
    }

    // MARK: - Scripts

    /// Ranges per script name used by the corpus. Unknown names return nil so
    /// `testCorpusIsWellFormed` fails loudly rather than skipping the check.
    private static let scriptRanges: [String: [ClosedRange<UInt32>]] = [
        "Arabic": [0x0600...0x06FF, 0x0750...0x077F, 0x08A0...0x08FF, 0xFB50...0xFDFF, 0xFE70...0xFEFF],
        "Cyrillic": [0x0400...0x04FF, 0x0500...0x052F],
        "Greek": [0x0370...0x03FF, 0x1F00...0x1FFF],
        "Han": [0x4E00...0x9FFF, 0x3400...0x4DBF],
        "Hebrew": [0x0590...0x05FF],
        "Latin": [0x0041...0x005A, 0x0061...0x007A, 0x00C0...0x024F],
    ]

    static func isKnownScript(_ name: String) -> Bool { scriptRanges[name] != nil }

    /// Share of `text`'s letters that belong to `script`, or nil if the script
    /// is unknown or the text has no letters at all.
    static func letterShare(ofScript script: String, in text: String) -> Double? {
        guard let ranges = scriptRanges[script] else { return nil }
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        guard !letters.isEmpty else { return nil }
        let inScript = letters.filter { scalar in ranges.contains { $0.contains(scalar.value) } }
        return Double(inScript.count) / Double(letters.count)
    }
}
