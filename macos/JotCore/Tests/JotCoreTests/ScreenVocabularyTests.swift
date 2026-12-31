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

    func testCredentialGrammarKeepsOnlySafeHints() {
        let secret = "FixtureSecretWord"
        let safe = "SafeControl"
        func check(_ input: String, key: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
            let expected = Set([safe] + [key].compactMap { $0 })
            let ranked = ScreenVocabulary.rankedCandidates(in: input)
            XCTAssertEqual(Set(ranked), expected, input, file: file, line: line)
            XCTAssertEqual(Set(terms(input)), expected, input, file: file, line: line)
        }

        for key in ["API_KEY", "AccessToken", "PassWord", "ClientSecret"] {
            for separator in [":", "="] {
                for before in ["", " "] {
                    for after in ["", " "] {
                        for quote in ["", "'", "\""] {
                            let value = quote.isEmpty ? secret : "\(quote)FirstPiece \(secret)\(quote)"
                            check("\(key)\(before)\(separator)\(after)\(value)\n\(safe)",
                                  key: separator == "=" ? key : nil)
                        }
                    }
                }
            }
        }
        for text in [
            #"{"token":"FixtureSecretWord"}"#, #"tail", "token":"FixtureSecretWord""#,
            #"don't let the user's "token":"FixtureSecretWord""#,
            #"{"token":"first\"FixtureSecretWord","app":"SafeControl","secret":"OtherSecret"}"#,
            #"curl -H "Authorization: Bearer FixtureSecretWord""#,
            #"'Bearer' FixtureSecretWord"#, #"Authorization: "Basic" FixtureSecretWord"#,
            #"curl -d "{\"token\":\"FixtureSecretWord SecondPiece\"}""#,
            "Authorization:Bearer \(secret)", "Authorization:\nBasic\t\(secret)",
            "X-Api-Key\t:\t\(secret)", "Bearer\n\(secret)", "password:\r\n'\(secret) SecondPiece'",
            "password: '\(secret) SecondPiece", #"password: "" "#, "token: ''",
            "https://api.example.com/?token=\(secret)", "host.com/?password=\(secret)",
            "\(secret)@example.org",
        ] {
            check("\(text)\n\(safe)")
        }
        for text in ["API_KEY=", "API_KEY = ", "API_KEY = \"\"", "API_KEY= ''"] {
            check("\(text)\n\(safe)", key: "API_KEY")
        }
        check(#"{"token":"FirstPiece","app":"SafeControl","password":"FixtureSecretWord"}"#)
        check(#"curl -d "{\"token\":\"FirstPiece\\\" SecondPiece\",\"app\":\"SafeControl\"}""#)
        let prefix = "\(safe) API_KEY = \""
        let clipped = String(repeating: " ", count: 6_000 - prefix.utf16.count - 10) + prefix + "FixtureSec"
        XCTAssertEqual(clipped.utf16.count, 6_000)
        check(clipped, key: "API_KEY")
    }

    func testDecoratedAndTypedCredentialLabelsCannotExposeTheirValues() {
        var fields = [
            "**Password**: FixtureSecretWord", "`API_KEY`: FixtureSecretWord",
            "[token]: FixtureSecretWord", "(Secret): FixtureSecretWord",
            #"os.environ["API_KEY"]="FixtureSecretWord""#, #"tokens["github"]="FixtureSecretWord""#,
            #"tokens [ "github" ] = "FixtureSecretWord SecondPiece""#,
            "TOKEN+=FixtureSecretWord", "token := \"FixtureSecretWord\"",
            "'password' => 'FixtureSecretWord SecondPiece'", "token == 'FixtureSecretWord'",
            "let apiToken: String = \"FixtureSecretWord\"", "apiToken:String=\"FixtureSecretWord\"",
            "token : String?= 'FixtureSecretWord SecondPiece'", "token : = 'FixtureSecretWord'",
            "**Password:** FixtureSecretWord", "Password: `FixtureSecretWord SecondPiece`",
            #"os.environ[ "API_KEY" ] = "FixtureSecretWord""#,
        ]
        let labels = ["**Password**", "API_KEY", "[token]", #"os.environ[ "API_KEY" ]"#,
                      #"tokens["github"]"#, "tokenList[0][1]"]
        for label in labels {
            for operation in ["=", " += ", ":=", "=>", " == ", ": String? = ", ":String="] {
                for value in ["FixtureSecretWord", "'FixtureSecretWord SecondPiece'", "\"FixtureSecretWord SecondPiece\""] {
                    fields.append(label + operation + value)
                }
            }
        }
        for field in fields {
            let input = "LeadingControl\n\(field)\nSafeControl"
            for hints in [ScreenVocabulary.rankedCandidates(in: input), terms(input)] {
                XCTAssertTrue(hints.contains("LeadingControl") && hints.contains("SafeControl"), field)
                XCTAssertTrue(Set(hints).isDisjoint(with: ["FixtureSecretWord", "SecondPiece"]), field)
            }
        }
    }

    func testCompoundTypesAndQuotedLabelsStopAtTheirOwnValue() {
        func check(_ input: String, line: UInt = #line) {
            let expected: Set<String> = ["LeadingControl", "SafeControl"]
            XCTAssertEqual(Set(ScreenVocabulary.rankedCandidates(in: input)), expected, input, line: line)
            XCTAssertEqual(Set(terms(input)), expected, input, line: line)
        }
        let types = [
            "string | null", "str | None", "Union[str, None]", "any Secret",
            "Secure & Sendable", "Dictionary<String, Optional<Token>>", "Map[str, Union[Token, None]]",
            "[String: Optional<Token>]", "(String, Int) -> Secret",
        ]
        for value in ["AcmeStaging", "'AcmeStaging SecondPiece'", "\"AcmeStaging SecondPiece\""] {
            for type in types {
                for separator in ["=", " = "] {
                    check("LeadingControl; let apiToken: \(type)\(separator)\(value); SafeControl")
                }
            }
            for quote in ["\"", "'", "`"] {
                for separator in [" ", ", ", ",", " , "] {
                    check("LeadingControl console.log(\(quote)token:\(quote)\(separator)\(value), \"SafeControl\")")
                }
            }
        }
        check(#"LeadingControl "api_key:" "AcmeStaging" SafeControl"#)
        check(#"LeadingControl console.log("token:", "AcmeStaging", "SafeControl")"#)
        check("LeadingControl password: AcmeStaging app=SafeControl")
        check("LeadingControl password: AcmeStaging\napp=SafeControl")
        check("LeadingControl token: AcmeSecret project=SafeControl")
        check("LeadingControl Authorization: Bearer AcmeSecret other=SafeControl")
        check(#"LeadingControl console.log("token:"); SafeControl"#)
        for boundary in [")", "}", "]", ";", "\n"] {
            check("LeadingControl \"token:\"\(boundary) SafeControl")
        }
        check(#"{app:"LeadingControl",token:"AcmeStaging",safe:"SafeControl"}"#)
        for value in ["null", "true", "42", "\"\"", "\" LeadingSpace SecretPiece\"", "\"AcmeStaging\""] {
            check(#"{"app":"LeadingControl","token":\#(value),"next":"SafeControl"}"#)
        }
        check(#"{"app":"LeadingControl","token":"AcmeStaging","next":"id=SafeControl"}"#)
        check(#"{"app":"LeadingControl","token:":"AcmeStaging","next":"SafeControl"}"#)
        check(#"curl -d "{\"app\":\"LeadingControl\",\"token:\":\"AcmeStaging\",\"next\":\"SafeControl\"}""#)
        check(#"{"app":"LeadingControl","next":"SafeControl"}"#)
    }

    func testWholeQuotedLabelsAndWrappedArgumentsKeepTheirNeighbors() {
        var count = 0
        func check(_ input: String, line: UInt = #line) {
            count += 1
            let safe = Set(["LeadingControl", "SafeControl"])
            let scrubbed = ScreenVocabulary.scrubbed(input)
            XCTAssertFalse(scrubbed.contains("AcmeStaging") || scrubbed.contains("SecondPiece"), input, line: line)
            XCTAssertEqual(Set(ScreenVocabulary.rankedCandidates(in: input)), safe, input, line: line)
            XCTAssertEqual(Set(terms(input)), safe, input, line: line)
        }
        for key in ["token", "API key", "access token", "secret value"] {
            for quote in ["\"", "'", "`", "\\\""] {
                for gap in ["", " ", "\t"] {
                    let name = quote + key + ":" + gap + quote
                    for separator in [",", ", ", ",\n  ", ":", " : ", ":\r\n\t"] {
                        for value in ["AcmeStaging", quote + "AcmeStaging SecondPiece" + quote] {
                            let after = quote + "SafeControl" + quote
                            let field = name + separator + value
                            if separator.contains(":") {
                                check("LeadingControl {" + field + "," + quote + "app" + quote + ":" + after + "}")
                            } else {
                                check("LeadingControl console.log(" + field + "," + after + ")")
                            }
                        }
                    }
                    check("LeadingControl " + name + "\nSafeControl")
                    check("LeadingControl " + name + "); SafeControl")
                    check("LeadingControl " + name + " " + quote + "AcmeStaging" + quote + " SafeControl")
                    check("LeadingControl {" + quote + key + quote + ":" + quote + "AcmeStaging" + quote + ",\"app\":\"SafeControl\"}")
                }
            }
        }
        XCTAssertEqual(count, 768)
        check(#""LeadingControl" token:"AcmeStaging SecondPiece" SafeControl"#)
        check(#"LeadingControl "  API key: ", "AcmeStaging SecondPiece", "SafeControl""#)
    }

    func testAnApostropheOrPreviousValueCannotSplitAQuotedCredential() {
        let hidden = Set(["AcmeStaging", "SecondPiece", "FinalWord"])
        let safe = Set(["LeadingControl", "SafeControl"])
        var count = 0
        func check(_ input: String) {
            count += 1
            let scrubbed = ScreenVocabulary.scrubbed(input)
            XCTAssertFalse(hidden.contains(where: scrubbed.contains), input)
            for hints in [ScreenVocabulary.rankedCandidates(in: input), terms(input)] {
                XCTAssertTrue(hidden.isDisjoint(with: hints), input)
                XCTAssertTrue(safe.isSubset(of: hints), input)
            }
        }
        for quote in ["\"", "'", "`", "\\\""] {
            let values = ["point-of-sale", "old!", "v1/", "Accept: */*", "done ", "done\t", "?", " ", "saved_", "foo.", "",
                          "value(", "value[", "value{", "value,", "value:", "value="]
            let prefixes = ["user's", "don't share", "isn't a", "OAuth2's"] + values.map { "note=" + quote + $0 + quote }
            let spaces = ["", " ", "\t"]
            let punctuation = [",", ":", ")", "}", "]", ";", "=", "$", " *", " ,", " :"]
            for prefix in prefixes {
                let before = "LeadingControl " + prefix + " "
                for gap in spaces {
                    for label in ["token", "access_token", "auth", "password"] {
                        let field = before + label + ":" + gap + quote
                        let argument = before + quote + gap + label + ": " + quote + ", " + quote
                        for inside in spaces + punctuation {
                            let start = field + inside + "AcmeStaging SecondPiece FinalWord"
                            check(start + quote + " SafeControl")
                            check(start + "\nSafeControl")
                        }
                        for inside in spaces {
                            check(argument + inside + "AcmeStaging SecondPiece FinalWord" + quote + " SafeControl")
                        }
                    }
                }
            }
        }
        XCTAssertEqual(count, 31_248)
        for mark in "([{,:=" {
            check("LeadingControl console.log(\"value\(mark)\",\" API key: \",\"AcmeStaging SecondPiece\",\"SafeControl\")")
            check("LeadingControl note=\"value\(mark)\" token:\"'AcmeStaging' SecondPiece\" SafeControl")
        }
    }

    func testPaddedLabelPositionsAreIndependentAndResetAtLineBoundaries() {
        let quotes = ["\"", "'", "`", "\\\""]
        let row = quotes.map { q in
            q + " API key: " + q + ", " + q + "AcmeStaging SecondPiece" + q
        }.joined(separator: " ")
        for lineBreak in ["\n", "\r\n", "\u{2028}"] {
            let prefix = quotes.joined(separator: " ") + lineBreak
            let body = String(repeating: row + " ", count: 18)
            let input = "LeadingControl " + body + prefix + body + "SafeControl"
            XCTAssertLessThanOrEqual(input.utf16.count, 6_000)
            let safe = Set(["LeadingControl", "SafeControl"])
            XCTAssertEqual(Set(ScreenVocabulary.rankedCandidates(in: input)), safe)
            XCTAssertEqual(Set(terms(input)), safe)
        }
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
