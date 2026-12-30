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

final class ScreenVocabularyTests: XCTestCase {
    func testScreenTitleMustFitWholeInTheUTF16Budget() {
        let exact = String(repeating: "😀", count: 3_000)
        XCTAssertEqual(ScreenTextReader.usableTitle(exact), exact)
        XCTAssertNil(ScreenTextReader.usableTitle(exact + "x"))
        XCTAssertNil(ScreenTextReader.usableTitle(String(repeating: "e\u{301}", count: 3_001)))
        XCTAssertNil(ScreenTextReader.usableTitle(""))
        XCTAssertNil(ScreenTextReader.usableTitle(nil))
    }

    /// A stand-in for the system lexicon: a few everyday words.
    private let learner = EditLearner(isOrdinaryWord: { ["file", "build", "swift", "moved", "today", "error", "tests", "passed", "answered"].contains($0) })

    private func terms(_ text: String, excluding known: Set<String> = [], limit: Int = ScreenVocabulary.maxTerms) -> [String] {
        ScreenVocabulary.terms(in: text, excluding: known, limit: limit, learner: learner)
    }

    /// What a terminal running a coding agent shows: identifiers and names,
    /// wrapped in everyday words that must never become hints.
    func testPicksIdentifiersAndNamesFromATerminal() {
        let found = terms("""
        ⏺ Update(JotCore/Sources/Learning/EditLearningCoordinator.swift)
        The build passed. Moved learnFromFix into the coordinator; tests passed.
        Ask Mansour before touching sanitized_vocabulary in WhisperJot today.
        """)
        XCTAssertTrue(found.contains("EditLearningCoordinator"))
        XCTAssertTrue(found.contains("learnFromFix"))
        XCTAssertTrue(found.contains("sanitized_vocabulary"))
        XCTAssertTrue(found.contains("WhisperJot"))
        XCTAssertTrue(found.contains("Mansour"))
        for everyday in ["The", "build", "passed", "swift", "today", "the", "into"] {
            XCTAssertFalse(found.contains(everyday), everyday)
        }
    }

    /// Keys, hashes and IDs on screen must never ride along with a dictation —
    /// including secrets with zero digits and bearer/header values.
    func testDropsAnythingThatCouldBeASecretOrAnID() {
        let found = terms("""
        export GEMINI_API_KEY=AIzaSyD3x9QkLm2vB7nR4tW8yZ0aC5eF1gH6iJ
        API_KEY=mySuperSecretToken
        Authorization: Bearer anotherPureAlphaSecretValue
        password: correctHorseBatteryStaple
        commit 4dcbec016d2cca27ed7445074cc95f7efd9d9a14
        session 0f8b2c1e-77aa-4b0e-9d3c-5a6b7c8d9e0f
        token sk-proj-Ab12Cd34Ef56Gh78Ij90Kl
        alpha sk-proj-AbCdEfGhIjKlMnOpQrSt
        jwt eyJhbGciOiJIUzI1NiJ9
        noise aBcDeFgHiJkLmNoPqRsT
        """)
        XCTAssertEqual(Set(found), ["GEMINI_API_KEY", "API_KEY"])
    }

    func testDropsLinksBareDomainsAndEmailAddressesWhole() {
        let found = terms("""
        see https://docs.wisprflow.ai/articles/Teach-Flow
        visit docs.wisprflow.ai/articles/Teach-Flow or api.openai.com or localhost:8080/health
        write to Mansour.Damanpak@example.com or www.SomeSite.com
        keep EditLearningCoordinator.swift and Node.js
        """)
        XCTAssertFalse(found.contains { $0.lowercased().contains("wisprflow") || $0 == "Teach-Flow" })
        XCTAssertFalse(found.contains { $0.lowercased().contains("openai") || $0.lowercased().contains("localhost") })
        XCTAssertFalse(found.contains { $0.contains("Damanpak") || $0 == "SomeSite" })
        XCTAssertTrue(found.contains("EditLearningCoordinator"))
    }

    func testRankedCandidatesMatchesTermsWithoutLexicon() {
        let candidates = ScreenVocabulary.rankedCandidates(in: "Alpha Bravo Bravo", excluding: ["alpha"])
        XCTAssertEqual(candidates, ["Bravo"])
    }

    /// A plain lowercase word seen once is as likely a typo as a term; seen
    /// again it is the user's jargon ("kubectl", "xcodegen").
    func testPlainUnknownWordsNeedTwoSightings() {
        XCTAssertEqual(terms("run xcodegen now"), [])
        XCTAssertEqual(terms("run xcodegen, then xcodegen again"), ["xcodegen"])
    }

    func testPrefersTheCasedFormAndCountsCaseVariantsTogether() {
        XCTAssertEqual(terms("gemini answered, then Gemini answered"), ["Gemini"])
    }

    func testSkipsWhatTheDictionaryAlreadySends() {
        XCTAssertEqual(terms("Kubernetes and Terraform", excluding: ["kubernetes"]), ["Terraform"])
    }

    func testRanksRepeatedIdentifiersFirstAndHonoursTheLimit() {
        let found = terms("Alpha Bravo Bravo Charlie Charlie Charlie", limit: 2)
        XCTAssertEqual(found, ["Charlie", "Bravo"])
    }

    func testCandidateShape() {
        XCTAssertTrue(ScreenVocabulary.isCandidate("gRPC"))
        XCTAssertTrue(ScreenVocabulary.isCandidate("GPT5"))
        XCTAssertFalse(ScreenVocabulary.isCandidate("ab"))
        XCTAssertFalse(ScreenVocabulary.isCandidate("3pm"))
        XCTAssertFalse(ScreenVocabulary.isCandidate("abc123"))
        XCTAssertFalse(ScreenVocabulary.isCandidate("build2026release"))
        XCTAssertFalse(ScreenVocabulary.isCandidate(String(repeating: "a", count: 41)))
    }
}
