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

import XCTest
@testable import JotCore

/// The strip removes subtitle credits and nothing else. Most of these tests
/// are about what it must NOT touch: this runs on a local model's output with
/// nothing between it and the user's cursor, so a false positive deletes
/// something they said.
final class LocalTranscriptHygieneTests: XCTestCase {

    private func strip(_ text: String) -> String { LocalTranscriptHygiene.strip(text) }

    // MARK: - What it removes

    func testACreditThatIsTheWholeTranscriptBecomesEmpty() {
        XCTAssertEqual(strip("Subtitles by the Amara.org community"), "")
        XCTAssertEqual(strip("  Amara.org  "), "")
        XCTAssertEqual(strip("Sous-titrage Société Radio-Canada"), "")
        XCTAssertEqual(strip("Untertitel der Amara.org-Community"), "")
    }

    func testPunctuationCaseAndApostrophesDoNotMatter() {
        XCTAssertEqual(strip("subtitles by the amara.org community."), "")
        XCTAssertEqual(strip("SUBTITLES BY THE AMARA.ORG COMMUNITY"), "")
        XCTAssertEqual(strip("Subtitles by the Amara-org community!"), "")
        XCTAssertEqual(strip("sous-titres réalisés par la communauté d'Amara.org"), "")
        XCTAssertEqual(strip("sous titres réalisés par la communauté d amara org"), "")
    }

    func testATrailingCreditIsRemovedAndTheSpeechIsKept() {
        XCTAssertEqual(
            strip("Ship the release notes today. Subtitles by the Amara.org community"),
            "Ship the release notes today."
        )
        XCTAssertEqual(
            strip("La réunion est reportée. Sous-titrage Société Radio-Canada"),
            "La réunion est reportée."
        )
    }

    /// A credit joined on with a comma rather than a full stop. The sentence
    /// boundary this used to require was never there, so the credit stayed in
    /// the user's text.
    func testACreditJoinedWithoutASentenceEndIsStillRemoved() {
        XCTAssertEqual(
            strip("on se voit demain, sous-titrage société radio canada."),
            "on se voit demain"
        )
    }

    func testOnlyOneCreditIsRemovedPerPass() {
        // Chaining removals is how a strip starts eating real sentences, so
        // the first one survives on purpose.
        XCTAssertEqual(
            strip("Hello there. Subtitles by Amara.org Subtitles by the Amara.org community"),
            "Hello there. Subtitles by Amara.org"
        )
    }

    // MARK: - What it must never touch

    func testOrdinarySpeechIsUntouched() {
        let kept = [
            "Remind me to call the dentist tomorrow at four.",
            "Let's ship it.",
            "",
            "No.",
            "I'll add subtitles by hand later.",
            "Amara said the org chart changed.",
            "J'écoute Radio-Canada",
            // The sign-offs a model also invents, which a person dictating a
            // video description says far more often than a model does.
            "Thanks for watching!",
            "Thanks for watching the build — it finally passed.",
            "Like and subscribe.",
            "Please subscribe to my channel.",
        ]
        for text in kept {
            XCTAssertEqual(strip(text), text.trimmingCharacters(in: .whitespacesAndNewlines), text)
        }
    }

    /// Only the end of a transcript is suspect: a credit the user read out
    /// mid-sentence is theirs.
    func testACreditThatIsNotAtTheEndIsKept() {
        for text in [
            "Subtitles by the Amara.org community, that's what shows at the end.",
            "She said subtitles by the Amara.org community and then left.",
        ] {
            XCTAssertEqual(strip(text), text)
        }
    }

    /// A credit short enough to appear inside real speech is only ever a
    /// whole transcript.
    func testAShortCreditIsNotCutOffALongerTranscript() {
        XCTAssertEqual(strip("The site is amara org"), "The site is amara org")
    }

    /// Every entry in the list behaves the way its length promises: a long
    /// one is cut off the end of a transcript, a short one only ever matches
    /// the whole of it.
    func testEachCreditIsCutOnlyWhenItIsLongEnough() {
        XCTAssertEqual(LocalTranscriptHygiene.credits.count, LocalTranscriptHygiene.creditPhrases.count)
        for credit in LocalTranscriptHygiene.credits {
            XCTAssertFalse(credit.isEmpty, "a credit with no letters or digits can never match")
            let phrase = credit.joined(separator: " ")
            XCTAssertEqual(strip(phrase), "", "\(phrase) must match as a whole transcript")
            let inSpeech = "I was reading \(phrase)"
            if credit.count >= LocalTranscriptHygiene.shortestSuffix {
                XCTAssertEqual(strip(inSpeech), "I was reading", phrase)
            } else {
                XCTAssertEqual(strip(inSpeech), inSpeech, "\(phrase) is too short to cut")
            }
        }
    }

    // MARK: - Tokenizing

    func testTokensAreRunsOfLettersAndDigits() {
        XCTAssertEqual(LocalTranscriptHygiene.tokens(of: "d'Amara.org").map(\.text), ["d", "amara", "org"])
        XCTAssertEqual(LocalTranscriptHygiene.tokens(of: "Radio-Canada.").map(\.text), ["radio", "canada"])
        XCTAssertEqual(LocalTranscriptHygiene.tokens(of: "ST' 501").map(\.text), ["st", "501"])
        XCTAssertEqual(LocalTranscriptHygiene.tokens(of: " , ").map(\.text), [])
    }

    // MARK: - Multi-line

    func testACreditOnItsOwnLineIsRemoved() {
        XCTAssertEqual(
            strip("First line\nSubtitles by the Amara.org community"), "First line"
        )
    }
}
