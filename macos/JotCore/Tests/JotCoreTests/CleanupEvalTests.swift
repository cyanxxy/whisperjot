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

/// The part of the cleanup eval that needs no network, so it runs on every
/// build: the corpus is coherent, and `ValidationGate` lets good cleanup
/// through while still catching the known failure modes.
///
/// The gate assertion is the load-bearing one. Cleanup quality itself can only
/// be measured against the live model (`CleanupEvalProbeTests`), but a gate
/// that rejects a correct cleanup costs the user the feature *silently* — the
/// dictation falls back to the raw transcript with nothing in the UI to say
/// why. Non-English cases are in the corpus for exactly that reason.
final class CleanupEvalTests: XCTestCase {

    private var corpus: CleanupEval.Corpus { CleanupEval.corpus }

    func testCorpusIsWellFormed() {
        XCTAssertEqual(corpus.version, 1, "bump the readers if the schema changed")
        XCTAssertFalse(corpus.cases.isEmpty)
        XCTAssertFalse(corpus.mustReject.isEmpty)

        let ids = corpus.cases.map(\.id) + corpus.mustReject.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "duplicate case ids: reports would be ambiguous")

        for evalCase in corpus.cases {
            XCTAssertNotNil(
                evalCase.toneCategory,
                "\(evalCase.id): \"\(evalCase.tone)\" is not a PromptV1.ToneCategory"
            )
            XCTAssertFalse(evalCase.raw.isEmpty, "\(evalCase.id): empty raw")
            XCTAssertFalse(evalCase.reference.isEmpty, "\(evalCase.id): empty reference")
            if let script = evalCase.script {
                XCTAssertTrue(
                    CleanupEval.isKnownScript(script),
                    "\(evalCase.id): unknown script \"\(script)\" — its check would be skipped"
                )
            }
            for pattern in [evalCase.pattern, evalCase.absentPattern].compactMap({ $0 }) {
                XCTAssertNoThrow(
                    try NSRegularExpression(pattern: pattern),
                    "\(evalCase.id): /\(pattern)/ does not compile"
                )
            }
        }
    }

    /// A corpus that contradicts itself would fail the live eval for the wrong
    /// reason, and the failure would look like a model regression.
    func testEveryReferenceSatisfiesItsOwnExpectations() {
        for evalCase in corpus.cases {
            let problems = CleanupEval.failures(of: evalCase.reference, for: evalCase)
            XCTAssertTrue(
                problems.isEmpty,
                "\(evalCase.id): the authored reference fails its own expectations — \(problems.joined(separator: "; "))"
            )
        }
    }

    func testGateAcceptsEveryReference() {
        for evalCase in corpus.cases {
            let verdict = ValidationGate.validate(raw: evalCase.raw, cleaned: evalCase.reference)
            XCTAssertTrue(
                verdict.accepted,
                """
                \(evalCase.id) [\(evalCase.language)]: the gate rejected a correct cleanup \
                (\(verdict.reason ?? "?")), so this dictation would silently insert the raw transcript.
                  raw:   \(evalCase.raw)
                  clean: \(evalCase.reference)
                """
            )
        }
    }

    func testGateRejectsEveryKnownBadOutput() {
        for rejection in corpus.mustReject {
            let verdict = ValidationGate.validate(raw: rejection.raw, cleaned: rejection.cleaned)
            XCTAssertFalse(
                verdict.accepted,
                "\(rejection.id): the gate accepted output it must reject — \(rejection.cleaned)"
            )
            XCTAssertTrue(
                verdict.reason?.hasPrefix(rejection.reasonPrefix) == true,
                "\(rejection.id): expected a \(rejection.reasonPrefix)* reason, got \(verdict.reason ?? "nil")"
            )
        }
    }

    /// The live suite builds its prompts this way, so a case whose tone never
    /// reaches the prompt would score the default path twice over.
    func testEveryCaseBuildsAPromptCarryingItsRawAndTone() throws {
        for evalCase in corpus.cases {
            let tone = try XCTUnwrap(evalCase.toneCategory)
            let prompt = PromptV1.cleanupPrompt(raw: evalCase.raw, tone: tone)
            XCTAssertTrue(prompt.contains(evalCase.raw), "\(evalCase.id): raw missing from the prompt")
            if !tone.block.isEmpty {
                XCTAssertTrue(prompt.contains(tone.block), "\(evalCase.id): \(evalCase.tone) tone block missing")
            }
        }
    }

    /// The corpus's non-English cases are only meaningful if the prompt still
    /// asks for the behaviour they test. No test can check that the model obeys
    /// — that is the live eval's job — but dropping the instruction while the
    /// cases stay green would be the worst of both.
    func testPromptStillAsksToKeepTheSpokenLanguage() {
        let prompt = PromptV1.cleanupPrompt(raw: "anything", tone: .neutral)
        XCTAssertTrue(
            prompt.contains("SAME language"),
            "the language-preservation rule is gone from PromptV1.rules, so a non-English dictation can be translated — the gate then rejects it and the user silently gets the raw transcript"
        )
        XCTAssertTrue(
            prompt.contains("speaker's own language"),
            "spoken punctuation no longer generalizes past English in PromptV1.rules"
        )
    }

    /// Coverage is part of the corpus's job: a regression in a category nobody
    /// wrote a case for is invisible. These are the categories CONTRIBUTING
    /// requires manual evidence for, plus the non-English path.
    func testCorpusCoversEveryCategoryThatNeedsEvidence() {
        let covered = Set(corpus.cases.map(\.category))
        for required in ["filler", "self-correction", "spoken-punctuation", "question-shaped",
                         "injection", "numbers", "tone", "non-english", "faithfulness"] {
            XCTAssertTrue(covered.contains(required), "no eval case covers \(required)")
        }
        let languages = Set(corpus.cases.map(\.language))
        XCTAssertGreaterThanOrEqual(
            languages.count, 3,
            "the cleanup prompt is authored in English; without several languages nothing catches it translating"
        )
    }
}
