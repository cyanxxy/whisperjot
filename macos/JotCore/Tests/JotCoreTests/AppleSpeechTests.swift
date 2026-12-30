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
import Speech
import XCTest
@testable import JotCore

/// The promises Apple Speech makes before it ever loads a model, and what it
/// does with a clip that has nothing in it. Both skip on a Mac with no
/// installed locale, which is what a clean CI machine is.
final class AppleSpeechTests: XCTestCase {
    func testLanguageReadinessUsesTheResolvedModelAndNeverFallsBack() async {
        let requested = Locale(identifier: "en_NL")
        let resolved = Locale(identifier: "en_US")
        for present in [true, false] {
            let ready = await AppleSpeech.languageReady(for: requested, resolve: { locale in
                XCTAssertEqual(locale, requested)
                return resolved
            }, installed: { locale in
                XCTAssertEqual(locale, resolved)
                return present
            })
            XCTAssertEqual(ready, present)
        }
        let unsupported = await AppleSpeech.languageReady(for: requested, resolve: { _ in nil }, installed: { _ in
            XCTFail("No language to check")
            return true
        })
        XCTAssertFalse(unsupported)
    }

    override func tearDown() {
        for key in ["transcriptionProvider", "appleSpeechLocale"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// A saved language must still name the same language after a round trip
    /// through settings — by its BCP-47 tag, which is the only thing that
    /// survives.
    ///
    /// `Locale` equality is identifier equality, and the two identifiers
    /// differ: the framework hands out `en_IE` while what we store and read
    /// back is `en-IE`. Settings' language picker tagged its rows with whole
    /// `Locale` values, so it came back with nothing selected after every
    /// reopen while the engine — which compares tags — went on working. Any
    /// comparison of a stored language against a framework one has to go
    /// through `identifier(.bcp47)`, and this is what says so.
    func testASavedLanguageSurvivesByItsTagNotByLocaleEquality() async throws {
        guard AppleSpeech.isAvailable else { throw XCTSkip("no on-device speech model on this Mac") }
        let supported = await AppleSpeech.supportedLocales()
        guard let offered = supported.first else { throw XCTSkip("no supported locales here") }

        SettingsStore().setAppleSpeechLocale(offered)
        let restored = try XCTUnwrap(SettingsStore().appleSpeechLocale)

        XCTAssertEqual(restored.identifier(.bcp47), offered.identifier(.bcp47))
        XCTAssertNotEqual(
            restored, offered,
            "If these are equal now, Locale stopped normalizing identifiers and the comment above is stale"
        )
    }

    /// A locale Apple supports but has not downloaded must say
    /// `.modelUnavailable`, which the coordinator KEEPS — the recording waits
    /// in History for the download — rather than failing. That is the same
    /// promise `ParakeetEngine` makes. `.network` here would spend a pointless
    /// retry; `.badRequest` would discard the row.
    func testASupportedButUninstalledLocaleIsModelUnavailableNotAFailure() async throws {
        guard AppleSpeech.isAvailable else { throw XCTSkip("no on-device speech model on this Mac") }
        let supported = await AppleSpeech.supportedLocales()
        var uninstalled: Locale?
        for locale in supported where !(await AppleSpeech.isInstalled(locale)) {
            uninstalled = locale
            break
        }
        guard let uninstalled else { throw XCTSkip("every supported locale is installed here") }
        // The engine resolves the request, finds no assets, and refuses —
        // rather than transcribing this language with another one's model.
        let engine = AppleSpeechEngine(locale: { uninstalled })
        let silence = try Self.writeSilentCAF()
        defer { try? FileManager.default.removeItem(at: silence) }
        do {
            let text = try await engine.transcribe(cafURL: silence, keywords: [], deadline: 10)
            XCTFail("\(uninstalled.identifier(.bcp47)) is not installed, yet it returned \(text.debugDescription)")
        } catch let error as TranscriptionError {
            guard case .modelUnavailable = error else {
                return XCTFail("expected .modelUnavailable, got \(error)")
            }
        }
    }

    /// The whole engine, for real, on a clip with nothing in it: it must come
    /// back empty rather than inventing a sentence. `.emptyTranscript` is the
    /// engine's own classification of that, and the coordinator reads it as
    /// silence (F9b), never as a failure.
    ///
    /// This runs Apple's model, so it needs an installed locale — but every
    /// Mac that can use this provider at all has one, which is exactly when
    /// the assertion matters.
    func testSilenceComesBackEmptyRatherThanInvented() async throws {
        guard AppleSpeech.isAvailable else { throw XCTSkip("no on-device speech model on this Mac") }
        guard let resolved = await AppleSpeech.resolvedLocale(),
              await AppleSpeech.isInstalled(resolved) else {
            throw XCTSkip("no installed Apple Speech locale on this Mac")
        }
        let silence = try Self.writeSilentCAF(seconds: 2)
        defer { try? FileManager.default.removeItem(at: silence) }
        do {
            let text = try await AppleSpeechEngine(locale: { resolved })
                .transcribe(cafURL: silence, keywords: [], deadline: 30)
            XCTAssertTrue(text.isEmpty, "silence must not become words, got \(text.debugDescription)")
        } catch TranscriptionError.emptyTranscript {
            // The engine turning "no text" into `.emptyTranscript`: correct.
        }
    }

    func testContextualPhrasesTrimDeduplicateAndCapAt100() {
        let raw = ["  ", "Kubernetes", "kubernetes", "  WhisperJot  ", ""] + (1...120).map { "Term\($0)" }
        let phrases = AppleSpeech.contextualPhrases(from: raw)
        XCTAssertEqual(phrases.count, AppleSpeech.maxContextualStrings)
        XCTAssertEqual(phrases.count, 100)
        XCTAssertEqual(phrases.first, "Kubernetes")
        XCTAssertEqual(phrases[1], "WhisperJot")
        XCTAssertEqual(phrases[2], "Term1")
        XCTAssertEqual(phrases.last, "Term98")
    }

    // MARK: - Helpers

    /// One second of 16 kHz mono silence, in the capture format. Shared with
    /// the other local-engine suites.
    static func writeSilentCAF(seconds: Double = 1) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("apple-speech-\(UUID().uuidString).caf")
        let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true
        )!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount(16_000 * seconds)
        // The buffer must be in the file's PROCESSING format, not its file
        // format: `AVAudioFile` converts on the way out, and handing it an
        // Int16 buffer for a Float32 processing format trips a CoreAudio
        // assertion rather than returning an error.
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames)!
        buffer.frameLength = frames
        for channel in 0..<Int(file.processingFormat.channelCount) {
            if let samples = buffer.floatChannelData?[channel] {
                samples.update(repeating: 0, count: Int(frames))
            }
        }
        try file.write(from: buffer)
        return url
    }
}
