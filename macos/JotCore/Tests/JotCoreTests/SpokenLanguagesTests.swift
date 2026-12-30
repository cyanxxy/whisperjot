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

/// What the languages a user speaks change about a request, and which answers
/// they rule out. Also replayed by the Windows port.
final class SharedVectorSpokenLanguagesTests: XCTestCase {

    struct Vector: Codable, Equatable {
        struct Language: Codable, Equatable { var code: String; var script: String }
        struct Field: Codable, Equatable { var name: String; var value: String }
        struct Hint: Codable, Equatable { var languages: [String]; var provider: String; var fields: [Field] }
        struct Answer: Codable, Equatable { var languages: [String]; var text: String; var plausible: Bool }
        struct Unheard: Codable, Equatable { var languages: [String]; var provider: String; var unheard: [String] }
        var catalog: [Language]
        var hints: [Hint]
        var answers: [Answer]
        var unheard: [Unheard]
    }

    private static let spoken: [[String]] = [[], ["en"], ["en", "fa"], ["ja"], ["xx"]]
    private static let texts = [
        "না", "نه، ممنون", "No, thanks.", "Нет", "いいえ", "不", "아니요", "42 — 7%", "", "Straße, naïve, ﬁne", "ＯＫ",
        // A name in its own script inside a sentence is not a misheard sentence.
        "Ask Наташа about it", "हाँ",
    ]

    func testSpokenLanguagesVectorMatchesSwift() throws {
        // The Windows replay only knows the shared services. TinyASR has
        // its own explicit language picker and never sends language hints.
        let providers = SettingsStore.TranscriptionProvider.allCases.filter { $0 != .tinyASR }
        for codes in Self.spoken {
            XCTAssertTrue(SpokenLanguages(codes).hintFields(for: .tinyASR).isEmpty)
        }
        try SharedVectors.check("spoken-languages.json", generated: Vector(
            catalog: SpokenLanguages.catalog.map { .init(code: $0.code, script: $0.script.rawValue) },
            hints: Self.spoken.flatMap { codes in
                providers.map { provider in
                    .init(languages: codes, provider: provider.rawValue, fields: SpokenLanguages(codes).hintFields(for: provider)
                        .map { .init(name: $0.name, value: $0.value) })
                }
            },
            answers: Self.spoken.flatMap { codes in
                Self.texts.map { .init(languages: codes, text: $0, plausible: SpokenLanguages(codes).couldHaveWritten($0)) }
            },
            unheard: [["en", "fa"], ["ar", "de", "hi"], []].flatMap { codes in
                [SettingsStore.TranscriptionProvider.parakeet, .gemini].map { provider in
                    .init(languages: codes, provider: provider.rawValue,
                          unheard: SpokenLanguages(codes).unheard(by: provider).map(\.code))
                }
            }
        ))
    }

    func testOnlyAnAnswerInAnotherAlphabetIsRuledOut() {
        let mine = SpokenLanguages(["en", "fa"])
        XCTAssertFalse(mine.couldHaveWritten("না"), "the Bengali that was typed for \"no\"")
        XCTAssertTrue(mine.couldHaveWritten("نه"))
        XCTAssertTrue(mine.couldHaveWritten("No."))
        XCTAssertTrue(SpokenLanguages(["fa"]).couldHaveWritten("GitHub"), "names come out in Latin in every language")
        XCTAssertTrue(SpokenLanguages.automatic.couldHaveWritten("না"), "nobody said which languages they speak")
    }

    func testARefusedHintIsDroppedNotTheDictation() async throws {
        var sent: [[String]] = []
        let heard = try await SpokenLanguages.sending(["xx"], none: []) { hints in
            sent.append(hints)
            guard hints.isEmpty else { throw TranscriptionError.badRequest("unknown language") }
            return "words"
        }
        XCTAssertEqual(heard, "words")
        XCTAssertEqual(sent, [["xx"], []])
    }
}
