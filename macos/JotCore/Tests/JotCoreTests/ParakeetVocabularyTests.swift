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

import AVFoundation
import XCTest
@testable import JotCore

/// Vocabulary boosting is opt-in and must stay invisible until all three of
/// its conditions hold: the switch on, the word-spotting model installed, and
/// terms worth biasing towards. Everything here is about that gate and the
/// term filter — the rescorer itself is FluidAudio's, and exercising it needs
/// two downloaded models and real speech (`ParakeetVocabularyProbeTests`).
final class ParakeetVocabularyTests: XCTestCase {

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "parakeetVocabularyBoosting")
    }

    // MARK: - The gate



    func testTheSwitchOffMeansNoBoostingEvenWithTerms() {
        SettingsStore().setParakeetVocabularyBoosting(false)
        XCTAssertFalse(ParakeetVocabulary.shouldBoost(keywords: ["Mansour", "WhisperJot"]))
    }

    func testNoTermsMeansNoBoostingEvenWhenOn() {
        SettingsStore().setParakeetVocabularyBoosting(true)
        XCTAssertFalse(
            ParakeetVocabulary.shouldBoost(keywords: []),
            "an empty Dictionary has nothing to bias towards, so the plain path is right"
        )
        // Terms too short to be usable are the same as none.
        XCTAssertFalse(ParakeetVocabulary.shouldBoost(keywords: ["a", "of"]))
    }

    /// With the switch on and real terms, the only remaining condition is the
    /// model — so the gate must follow it exactly.
    func testWithTermsItFollowsWhetherTheModelIsInstalled() {
        SettingsStore().setParakeetVocabularyBoosting(true)
        XCTAssertEqual(
            ParakeetVocabulary.shouldBoost(keywords: ["Mansour"]),
            ParakeetVocabulary.isInstalled
        )
    }

    // MARK: - Which terms survive

    func testShortTermsAreDropped() {
        // FluidAudio's rescorer drops terms under `minTermLength`, so ours
        // does too and the count Settings shows is the count that is used.
        XCTAssertEqual(ParakeetVocabulary.usableTerms(from: ["a", "of", "the", "Mansour"]), ["the", "Mansour"])
        XCTAssertEqual(ParakeetVocabularySettings.minimumTermLength, 3)
    }

    /// A GGUF model reads the terms as text, so two characters are enough.
    func testTwoCharacterTermsReachAGGUFModel() {
        XCTAssertEqual(
            ParakeetVocabulary.usableTerms(from: ["AI", "東京", "x"], minimumLength: GGUFEngine.minimumTermLength),
            ["AI", "東京"]
        )
    }

    func testTermsAreTrimmed() {
        XCTAssertEqual(ParakeetVocabulary.usableTerms(from: ["  Mansour  ", "\nWhisperJot\n"]), ["Mansour", "WhisperJot"])
    }

    func testDuplicatesAreRemovedCaseInsensitivelyKeepingTheFirstSpelling() {
        XCTAssertEqual(
            ParakeetVocabulary.usableTerms(from: ["WhisperJot", "whisperjot", "WHISPERJOT"]),
            ["WhisperJot"],
            "one term per word, spelled the way the user wrote it first"
        )
    }

    func testOrderIsPreserved() {
        let terms = ["Parakeet", "Gemini", "Mansour"]
        XCTAssertEqual(ParakeetVocabulary.usableTerms(from: terms), terms)
    }

    func testWhitespaceOnlyTermsAreDropped() {
        XCTAssertEqual(ParakeetVocabulary.usableTerms(from: ["   ", "\n\n", "Mansour"]), ["Mansour"])
    }

    func testTheTermListIsCapped() {
        let many = (0..<200).map { "term\($0)" }
        let used = ParakeetVocabulary.usableTerms(from: many)
        XCTAssertEqual(used.count, ParakeetVocabularySettings.maximumTerms)
        XCTAssertEqual(used.first, "term0", "the cap keeps Dictionary order, so the first terms win")
        XCTAssertEqual(ParakeetVocabularySettings.maximumTerms, 64)
    }

    /// Biasing uses the Dictionary and only the Dictionary, never the screen
    /// terms that `EngineTranscriptionService` merges into `keywords`: every
    /// term is spotted against the audio, and those are guesses. An empty
    /// Dictionary means no biasing, not "bias towards the screen".
    func testBiasTermsAreTheDictionaryOnly() {
        XCTAssertEqual(ParakeetEngine.biasTerms, DictionaryStore().sanitizedVocabulary())
    }

    // MARK: - Feeding the clip



    // MARK: - Where the model lives

}

/// Opt-in: downloads the word-spotting model and runs the boosted path for
/// real. Needs the Parakeet model installed as well, and several hundred
/// megabytes of download on a cold machine.
///
///     JOT_VOCAB_PROBE=1 swift test --package-path macos/JotCore --filter ParakeetVocabularyProbeTests
final class ParakeetVocabularyProbeTests: XCTestCase {

    func testTheBoostedPathProducesATranscript() async throws {
        guard ProcessInfo.processInfo.environment["JOT_VOCAB_PROBE"] == "1" else {
            throw XCTSkip("opt-in: set JOT_VOCAB_PROBE=1")
        }
        let variant = ParakeetModel.selected
        guard ParakeetModel.isInstalled(variant) else { throw XCTSkip("\(variant.rawValue) is not downloaded") }
        if !ParakeetVocabulary.isInstalled {
            try await ParakeetVocabulary.download { print("CTC download \($0)") }
        }
        SettingsStore().setParakeetVocabularyBoosting(true)
        defer { UserDefaults.standard.removeObject(forKey: "parakeetVocabularyBoosting") }
        XCTAssertTrue(ParakeetVocabulary.shouldBoost(keywords: ["WhisperJot"]))

        // Silence, so this asserts the plumbing rather than accuracy: the
        // boosted path has to run end to end and come back with a string.
        let silence = try AppleSpeechTests.writeSilentCAF(seconds: 3)
        defer { try? FileManager.default.removeItem(at: silence) }
        let text = try await ParakeetRuntime.shared.transcribe(
            silence, variant: variant, keywords: ["WhisperJot", "Mansour"]
        )
        print("boosted transcript: \(text.debugDescription)")
    }

    /// The second dictation, which is the one that broke: the boosted path
    /// kept its `SlidingWindowAsrManager` between clips, and one of those
    /// takes audio once. Every dictation after the first came back empty in
    /// 0 ms, on clear speech. Point it at a 16 kHz mono Int16 CAF.
    ///
    ///     JOT_VOCAB_PROBE=1 JOT_VOCAB_CLIP=/path/to/speech.caf \
    ///       swift test --package-path macos/JotCore --filter ParakeetVocabularyProbeTests/testEveryClip
    func testEveryClipIsTranscribedNotOnlyTheFirst() async throws {
        guard ProcessInfo.processInfo.environment["JOT_VOCAB_PROBE"] == "1",
              let path = ProcessInfo.processInfo.environment["JOT_VOCAB_CLIP"] else {
            throw XCTSkip("opt-in: set JOT_VOCAB_PROBE=1 and JOT_VOCAB_CLIP=<caf>")
        }
        let variant = ParakeetModel.selected
        guard ParakeetModel.isInstalled(variant) else { throw XCTSkip("\(variant.rawValue) is not downloaded") }
        guard ParakeetVocabulary.isInstalled else { throw XCTSkip("the word-spotting model is not downloaded") }
        SettingsStore().setParakeetVocabularyBoosting(true)
        defer { UserDefaults.standard.removeObject(forKey: "parakeetVocabularyBoosting") }

        let clip = URL(fileURLWithPath: path)
        let keywords = ["WhisperJot", "Mansour"]
        var transcripts: [String] = []
        for _ in 0..<3 {
            let started = ContinuousClock.now
            let text = try await ParakeetRuntime.shared.transcribe(clip, variant: variant, keywords: keywords)
            print("boosted transcript in \(ContinuousClock.now - started): \(text.debugDescription)")
            transcripts.append(text)
        }
        XCTAssertFalse(transcripts[0].isEmpty, "the clip must be speech the model can hear")
        XCTAssertEqual(transcripts[1], transcripts[0], "the second dictation must be transcribed like the first")
        XCTAssertEqual(transcripts[2], transcripts[0])
    }
}
