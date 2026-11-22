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

import XCTest
@testable import JotCore

final class AXReadBackTests: XCTestCase {
    func testExactMatchPreservesContextAndLocation() {
        let prefix = "notes from standup: "
        let inserted = "deploy kubernetes today"
        let matched = AXReadBack.matchInserted(inserted: inserted, in: prefix + inserted, windowStart: 100)
        XCTAssertEqual(
            matched,
            AXReadBack.MatchedInsertion(location: 120, inserted: inserted, contextBefore: prefix)
        )
    }

    /// Apple Notes, Mail, Messages and Slack auto-convert straight quotes into
    /// curly ones as soon as text lands. Capture must match and keep the
    /// field's actual text so contractions stay LCS anchors when diffed later.
    func testMatchesSmartQuotesAndKeepsActualFieldText() throws {
        let prefix = "Message: "
        let inserted = "I don't think \"kubernetes\" works."
        let field = "I don\u{2019}t think \u{201C}kubernetes\u{201D} works."
        let matched = try XCTUnwrap(
            AXReadBack.matchInserted(inserted: inserted, in: prefix + field, windowStart: 0)
        )
        XCTAssertEqual(matched.location, prefix.utf16.count)
        XCTAssertEqual(matched.inserted, field)
        XCTAssertEqual(matched.contextBefore, prefix)

        let learner = EditLearner()
        let edited = "I don\u{2019}t think \u{201C}Kubernetes\u{201D} works."
        let found = learner.corrections(
            inserted: matched.inserted,
            contextBefore: matched.contextBefore,
            window: matched.contextBefore + edited,
            windowIsClipped: false
        )
        XCTAssertEqual(found, [LearnedCorrection(wrong: "kubernetes", right: "Kubernetes", kind: .casing)])
    }

    func testMatchesSmartDashesAndEllipsisWithShrunkUTF16Length() throws {
        let prefix = "Draft: "
        let inserted = "wait -- maybe... kubernetes"
        let field = "wait \u{2014} maybe\u{2026} kubernetes"
        let matched = try XCTUnwrap(
            AXReadBack.matchInserted(inserted: inserted, in: prefix + field, windowStart: 50)
        )
        XCTAssertEqual(matched.location, 50 + prefix.utf16.count)
        XCTAssertEqual(matched.inserted, field)
        XCTAssertEqual(matched.contextBefore, prefix)
    }

    /// When "Press Return after inserting" is on, multi-line editors insert a
    /// line break (and sometimes auto-indent spaces) right after the dictation.
    func testMatchesBeforeTrailingReturnAndAutoIndent() throws {
        let prefix = "  - "
        let inserted = "ship kubernetes"
        for trailing in ["\n", "\r\n", "\r", "\n    "] {
            let matched = try XCTUnwrap(
                AXReadBack.matchInserted(inserted: inserted, in: prefix + inserted + trailing, windowStart: 10),
                "trailing: \(trailing.debugDescription)"
            )
            XCTAssertEqual(matched.location, 10 + prefix.utf16.count)
            XCTAssertEqual(matched.inserted, inserted)
            XCTAssertEqual(matched.contextBefore, prefix)
        }
    }

    func testEmojiInContextCountsUTF16Units() throws {
        let prefix = "done 🎉🎉 next: "
        let inserted = "I'm on kubernetes"
        let field = "I\u{2019}m on kubernetes"
        let matched = try XCTUnwrap(
            AXReadBack.matchInserted(inserted: inserted, in: prefix + field, windowStart: 0)
        )
        XCTAssertEqual(matched.location, prefix.utf16.count)
        XCTAssertEqual(matched.contextBefore, prefix)
    }

    func testNonMatchingTextStillFails() {
        XCTAssertNil(AXReadBack.matchInserted(inserted: "hello world", in: "different text", windowStart: 0))
        XCTAssertNil(AXReadBack.matchInserted(inserted: "hello world", in: "hello world\n\n", windowStart: 0))
    }
}
