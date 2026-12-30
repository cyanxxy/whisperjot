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

/// The diff behind the HUD's "here is what got removed" animation. It runs on
/// every live dictation and its output is shown to the user, so it has to be
/// right about ordinary speech and, more importantly, has to fail quietly on
/// speech it cannot align.
final class TranscriptDiffTests: XCTestCase {

    private func cutText(_ segments: [TranscriptDiff.Segment]) -> String {
        segments.filter(\.isCut).map(\.text).joined().trimmingCharacters(in: .whitespaces)
    }
    private func keptText(_ segments: [TranscriptDiff.Segment]) -> String {
        segments.filter { !$0.isCut }.map(\.text).joined()
    }

    /// Joining every segment must reproduce the original exactly, or the HUD
    /// would render a sentence the user never said.
    private func assertLossless(_ segments: [TranscriptDiff.Segment], _ original: String,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(segments.map(\.text).joined(), original,
                       "segments must reassemble the original verbatim text", file: file, line: line)
    }

    /// The landing page's own example.
    func testFillersAndSelfCorrectionAreCut() {
        let said = "umm, so let's meet at 1pm — actually, no, make it 2pm"
        let clean = "Let's meet at 2pm."
        let segments = TranscriptDiff.segments(verbatim: said, cleaned: clean)
        assertLossless(segments, said)

        let cut = cutText(segments)
        XCTAssertTrue(cut.contains("umm"), "filler must be marked, got cuts: \(cut)")
        XCTAssertTrue(cut.contains("actually"), "self-correction must be marked, got cuts: \(cut)")
        XCTAssertTrue(cut.contains("1pm"), "the replaced time must be marked, got cuts: \(cut)")
        XCTAssertTrue(keptText(segments).contains("2pm"), "the surviving time must be kept")
    }

    /// The user's own sentence from dogfooding.
    func testRealDictationKeepsTheSubstance() {
        let said = "hey um turn this call from 2pm to 3pm"
        let clean = "Hey, turn this call from 2pm to 3pm."
        let segments = TranscriptDiff.segments(verbatim: said, cleaned: clean)
        assertLossless(segments, said)
        XCTAssertTrue(cutText(segments).contains("um"), "the filler should be the cut")
        let kept = keptText(segments)
        for word in ["turn", "call", "2pm", "3pm"] {
            XCTAssertTrue(kept.contains(word), "\(word) must survive")
        }
    }

    /// Punctuation and capitalisation are what smart mode ADDS. Comparing raw
    /// text would mark every word as removed and paint the whole sentence red.
    func testPunctuationAndCasingAreNotTreatedAsEdits() {
        let said = "lets meet at 2pm"
        let clean = "Let's meet at 2pm."
        let segments = TranscriptDiff.segments(verbatim: said, cleaned: clean)
        assertLossless(segments, said)
        XCTAssertEqual(cutText(segments), "", "casing and punctuation must not read as removals")
    }

    func testNothingRemovedYieldsOneKeptSegment() {
        let said = "turn the call to 3pm"
        let segments = TranscriptDiff.segments(verbatim: said, cleaned: "Turn the call to 3pm.")
        XCTAssertEqual(segments.filter(\.isCut).count, 0)
        assertLossless(segments, said)
    }

    /// If the model rewrote wholesale rather than trimmed, there is no honest
    /// edit to show. Marking the entire sentence as deleted would be a bug
    /// rendered at full size, so it must fail to "no edit".
    func testUnrelatedTextsShowNoEdit() {
        let said = "the quick brown fox"
        let segments = TranscriptDiff.segments(verbatim: said, cleaned: "completely different words here")
        XCTAssertEqual(segments.count, 1)
        XCTAssertFalse(segments[0].isCut, "an unalignable pair must render as unedited, never all-red")
        assertLossless(segments, said)
    }

    /// Order matters: a repeated word must be matched in sequence, not by mere
    /// membership, or the first "1pm" would survive because a later one exists.
    func testRepeatedWordsMatchInOrder() {
        let said = "meet at 1pm no meet at 2pm"
        let clean = "Meet at 2pm."
        let segments = TranscriptDiff.segments(verbatim: said, cleaned: clean)
        assertLossless(segments, said)
        XCTAssertTrue(cutText(segments).contains("1pm"), "the abandoned time must be cut, got: \(cutText(segments))")
    }

    func testEmptyInputsAreSafe() {
        XCTAssertEqual(TranscriptDiff.segments(verbatim: "", cleaned: "anything"), [])
        let segments = TranscriptDiff.segments(verbatim: "some words", cleaned: "")
        XCTAssertEqual(segments.count, 1)
        XCTAssertFalse(segments[0].isCut)
    }

    /// Adjacent words of the same kind coalesce, so the UI animates a few runs
    /// rather than one span per word.
    func testAdjacentTokensCoalesce() {
        let said = "umm uh so let's go"
        let segments = TranscriptDiff.segments(verbatim: said, cleaned: "Let's go.")
        assertLossless(segments, said)
        XCTAssertLessThanOrEqual(segments.count, 2, "three consecutive fillers should be one run, got \(segments)")
    }

    /// Whitespace must survive intact — the collapse animation removes the run
    /// including its trailing space, and a lost space would jam words together.
    func testWhitespaceIsPreserved() {
        let said = "hello   world  again"
        let segments = TranscriptDiff.segments(verbatim: said, cleaned: "Hello world again.")
        assertLossless(segments, said)
    }

    func testLeadingWhitespaceStaysWithTheFirstWord() {
        let said = "\r\n\t one\u{a0}um two  "
        let runs = TranscriptDiff.segments(verbatim: said, cleaned: "One two.")
        XCTAssertEqual(runs.map(\.text), ["\r\n\t one\u{a0}", "um ", "two  "])
        XCTAssertTrue(runs.map(\.text).joined().utf8.elementsEqual(said.utf8))
    }

    func testCollapsedCorrectionMatchesFinalTextExactly() {
        for (said, final) in [
            ("um can you send it", "Can you send it?"),
            ("\r\n\t one\u{a0}um two  ", "One two."),
            ("so hello uh world um", "Hello,\n\nworld!"),
            ("well meet at 1pm actually 2pm", "Meet at 2pm.")
        ] {
            let edit = TranscriptDiff.Correction(verbatim: said, cleaned: final)
            XCTAssertTrue(edit.segments.contains(where: \.isCut))
            XCTAssertTrue(keptText(edit.segments).utf8.elementsEqual(final.utf8))
        }
    }

    func testTrailingCutKeepsItsSeparatorOnlyUntilCollapse() {
        let runs = TranscriptDiff.removals(verbatim: "send it um", cleaned: "Send it.")
        XCTAssertEqual(runs.map(\.text).joined(), "Send it. um")
        XCTAssertEqual(keptText(runs), "Send it.")
    }

    func testSymbolsAndIdentifiersSurviveTheDisplayCheck() {
        for item in ["C++", "C#", "A+B", "foo_bar", "x.y", "€50", "50%"] {
            let runs = TranscriptDiff.removals(verbatim: "um use " + item, cleaned: "Use " + item + ".")
            XCTAssertEqual(keptText(runs), "Use " + item + ".")
        }
        for item in ["foo_bar", "foo.bar", "foo-bar", "foo@bar"] {
            XCTAssertEqual(TranscriptDiff.removals(verbatim: "um use " + item, cleaned: "use foobar"), [])
        }
    }

    func testLongInputsSkipAnimationWithoutTruncatingTheOriginal() {
        for text in [String(repeating: "a ", count: 257), String(repeating: "a", count: 4097)] {
            let said = "um " + text
            XCTAssertEqual(TranscriptDiff.segments(verbatim: said, cleaned: text),
                           [.init(text: said, isCut: false)])
            XCTAssertEqual(TranscriptDiff.removals(verbatim: said, cleaned: text), [])
            XCTAssertEqual(TranscriptDiff.segments(verbatim: "um a", cleaned: "a " + text),
                           [.init(text: "um a", isCut: false)])
        }
    }

    /// The animation only takes words away, so what it closes up on must be the
    /// sentence that was inserted.
    func testRemovalsAreOnlyShownWhenTheyAreTheWholeEdit() {
        let shown = TranscriptDiff.removals(
            verbatim: "umm, so let's meet at 1pm — actually, no, make it 2pm",
            cleaned: "Let's meet at 2pm."
        )
        XCTAssertTrue(cutText(shown).contains("1pm"))

        XCTAssertEqual(TranscriptDiff.removals(verbatim: "please call john", cleaned: "Please call Joan."), [],
                       "a replaced word would be struck out and its replacement never shown")
        XCTAssertEqual(TranscriptDiff.removals(verbatim: "um send it today", cleaned: "Send it to Ana today."), [],
                       "an added word would be missing from the sentence shown")
        XCTAssertEqual(TranscriptDiff.removals(verbatim: "um pay 150 today", cleaned: "Pay 1.50 today."), [],
                       "a different amount would be shown than the one inserted")
    }
}
