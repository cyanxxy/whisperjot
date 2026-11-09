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

/// The subtitle credits a speech model writes when it hears nothing worth
/// transcribing.
///
/// Models trained on subtitled video learn that broadcast audio ends with a
/// credit line, and on a trailing pause or a breath they append one nobody
/// said — Whisper's "Subtitles by the Amara.org community" is the famous one.
/// The speech gate (`SpeechGate`) is the real defence and runs first; this is
/// the second line, for a clip that held speech *and* picked up a credit at
/// the end.
///
/// The rule is deliberately narrow, because the cost of being wrong is
/// deleting something the user said:
///
///  - only the END of a transcript is suspect: the same words anywhere else
///    are kept;
///  - a phrase matches on its runs of letters and digits alone, so case,
///    punctuation, hyphens and apostrophes may differ and nothing else may —
///    no stemming, no fuzzy distance;
///  - a credit of fewer than `shortestSuffix` runs is removed only when it is
///    the whole transcript, because a short phrase can land inside ordinary
///    speech;
///  - one pass, so a transcript ending in two credits loses the last one
///    only. Hex strips repeatedly; a single pass is the stricter of the two
///    and the strip is the part of this app that can delete a user's words.
///
/// The list holds subtitle and transcription credits only — never an ordinary
/// thing a person might say. It once carried "thanks for watching", "like and
/// subscribe" and the other sign-offs that Whisper also invents, and those
/// came out: they are among the most likely sentences a person dictating a
/// video description would actually speak, and a silent deletion of their
/// last sentence is worse than a stray line they can see and delete. Hex,
/// which has shipped this filter against the same models
/// (`anomalyco/hex`, `transcription/subtitle_credits.rs`, read 2026-11-08),
/// lists credits and nothing else for the same reason. Its localized credits
/// are here too, because our Whisper models transcribe those languages.
///
/// It runs on local models, where the raw text is the final text. The cloud
/// services have their own cleanup pass and `ValidationGate` behind it.
public enum LocalTranscriptHygiene {

    /// A credit as its publisher writes it. Matching is on letters and digits
    /// only, so the punctuation here is for the reader.
    static let creditPhrases: [String] = [
        "Subtitles by the Amara.org community",
        "Subtitles by Amara.org",
        "Subtitles created by the Amara.org community",
        "Subtitling by the Amara.org community",
        "Amara.org",
        "Transcription by CastingWords.com",
        "Transcription by CastingWords",
        "Subs by HoneyBunny.yarn",
        // Hex's, observed on the same model families in these languages.
        "Sous-titrage Société Radio-Canada",
        "Sous-titrage ST' 501",
        "Sous-titres réalisés par la communauté d'Amara.org",
        "Sous-titres par la communauté d'Amara.org",
        "Untertitel der Amara.org-Community",
    ]

    /// Fewest runs of letters or digits a credit must have before it may be
    /// cut off the end of a longer transcript. Below this a phrase is short
    /// enough to appear in something a person said ("the site is amara org"),
    /// so it only counts as a whole transcript.
    static let shortestSuffix = 4

    /// Every credit as its tokens, longest first so the longer of two
    /// overlapping credits is the one removed.
    static let credits: [[String]] = creditPhrases
        .map { tokens(of: $0).map(\.text) }
        .sorted { $0.count > $1.count }

    /// `transcript` with a trailing credit removed, or unchanged when it ends
    /// in something the user said. An empty string means the whole transcript
    /// was one — the caller should read that as silence, not as a
    /// transcription failure.
    public static func strip(_ transcript: String) -> String {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        let spoken = tokens(of: trimmed)
        guard !spoken.isEmpty else { return trimmed }

        for credit in credits where credit.count <= spoken.count {
            guard spoken.suffix(credit.count).map(\.text) == credit else { continue }
            // The whole transcript, whatever its length.
            if credit.count == spoken.count { return "" }
            // Part of a longer transcript: only a phrase too long to be
            // ordinary speech may be cut.
            guard credit.count >= shortestSuffix else { continue }
            let cut = spoken[spoken.count - credit.count].start
            return String(trimmed[trimmed.startIndex..<cut])
                // The punctuation that joined the credit on goes with it; a
                // full stop is the user's sentence ending and stays.
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\r,;:-–—"))
        }
        return trimmed
    }

    /// One run of letters or digits, and where it starts.
    struct Token: Equatable {
        var text: String
        var start: String.Index
    }

    /// Every run of letters or digits in `text`, lowercased. Everything else
    /// — spaces, punctuation, hyphens, apostrophes — separates, which is what
    /// makes "d'Amara.org" and "d Amara org" the same three runs.
    static func tokens(of text: String) -> [Token] {
        var out: [Token] = []
        var start: String.Index?
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character.isLetter || character.isNumber {
                if start == nil { start = index }
            } else if let begin = start {
                out.append(Token(text: text[begin..<index].lowercased(), start: begin))
                start = nil
            }
            index = text.index(after: index)
        }
        if let begin = start {
            out.append(Token(text: text[begin...].lowercased(), start: begin))
        }
        return out
    }
}
