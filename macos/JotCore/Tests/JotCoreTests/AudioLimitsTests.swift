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

/// The vendor ceilings, checked before an upload rather than discovered by it.
final class AudioLimitsTests: XCTestCase {
    /// What F20 actually produces: a 10-minute recording at 16 kHz mono. FLAC
    /// usually halves it, but barely-compressible audio approaches raw PCM.
    private let typicalTenMinuteFLAC = 10 * 60 * 16_000 // ~16 kB/s
    private let worstCaseTenMinutePCM = 10 * 60 * 32_000 // no compression at all

    func testATypicalCappedRecordingFitsEveryProvider() throws {
        for provider in AudioLimits.Provider.allCases {
            XCTAssertNoThrow(
                try AudioLimits.checkInlineRequest(audioBytes: typicalTenMinuteFLAC, provider: provider),
                "\(provider) must accept an ordinary 10-minute dictation"
            )
        }
    }

    /// Base64 is 4/3 of the bytes, and Gemini inlines the audio in the JSON
    /// body — so the 20 MB request ceiling is reached by ~14.5 MB of audio,
    /// which poorly-compressing 10-minute audio can exceed.
    func testGeminiCountsBase64Expansion() {
        XCTAssertThrowsError(
            try AudioLimits.checkInlineRequest(audioBytes: worstCaseTenMinutePCM, provider: .gemini)
        ) { error in
            guard case .badRequest(let message) = error as? TranscriptionError else {
                return XCTFail("expected a permanent failure, got \(error)")
            }
            XCTAssertTrue(message.contains("Gemini"), "the message names the provider: \(message)")
            XCTAssertTrue(message.contains("History"), "and says the audio is not lost: \(message)")
        }
        // The same bytes as a multipart upload spend no base64 overhead.
        XCTAssertNoThrow(try AudioLimits.checkUpload(audioBytes: worstCaseTenMinutePCM, provider: .openAI))
    }

    /// Meta's own limit is exactly F20's recording cap, and the trailing-speech
    /// capture can tip a capped recording just past it.
    func testMetaRejectsJustOverTenMinutes() {
        XCTAssertNoThrow(try AudioLimits.checkDuration(599, provider: .meta))
        XCTAssertThrowsError(try AudioLimits.checkDuration(601.5, provider: .meta)) { error in
            guard case .badRequest(let message) = error as? TranscriptionError else {
                return XCTFail("expected a permanent failure, got \(error)")
            }
            XCTAssertTrue(message.contains("10 min"), "the message names the limit: \(message)")
        }
        // No other provider has a documented duration ceiling.
        for provider in AudioLimits.Provider.allCases where provider != .meta {
            XCTAssertNoThrow(try AudioLimits.checkDuration(601.5, provider: provider))
        }
    }

    /// Byte count is an exact duration for this app, because every capture is
    /// 16 kHz mono Int16.
    func testPCMDurationMatchesTheCaptureFormat() {
        XCTAssertEqual(AudioLimits.pcm16Duration(bytes: 44 + 32_000), 1, accuracy: 0.001)
        XCTAssertEqual(AudioLimits.pcm16Duration(bytes: 44), 0, accuracy: 0.001)
        XCTAssertEqual(AudioLimits.pcm16Duration(bytes: 0), 0, accuracy: 0.001, "a truncated file is not negative time")
    }

    func testMetaDurationUsesTheEncodedRateAndActualPayloadSize() {
        for rate in [16_000, 24_000] {
            let wav = WAVEncoder.wav(pcm: Data(count: rate * 2), sampleRate: rate)
            XCTAssertEqual(AudioLimits.pcm16Duration(wav: wav), 1)
        }
        XCTAssertEqual(AudioLimits.pcm16Duration(wav: Data(count: 43)), 0)
        for rate in [0, 48_000] {
            let wav = WAVEncoder.wav(pcm: Data(count: 32_000), sampleRate: rate)
            XCTAssertEqual(AudioLimits.pcm16Duration(wav: wav), 1)
        }
    }

    /// A limit that refuses an ordinary dictation would be worse than no limit
    /// at all, so the headroom is asserted rather than assumed.
    func testShortDictationsAreNeverRefused() throws {
        let fiveSeconds = 5 * 16_000
        for provider in AudioLimits.Provider.allCases {
            XCTAssertNoThrow(try AudioLimits.checkInlineRequest(audioBytes: fiveSeconds, provider: provider))
            XCTAssertNoThrow(try AudioLimits.checkUpload(audioBytes: fiveSeconds, provider: provider))
            XCTAssertNoThrow(try AudioLimits.checkDuration(5, provider: provider))
        }
    }

    /// An AudioLimits refusal is a local size/duration cap, not the remote API
    /// rejecting keywords — EngineTranscriptionService must not re-encode and
    /// retry with `keywords: []`.
    func testEngineServiceDoesNotRetryAudioLimitErrorsWithoutKeywords() async {
        final class CountingEngine: TranscriptionEngine, @unchecked Sendable {
            let modelID = "limit-test"
            private let lock = NSLock()
            private var _calls = 0
            var calls: Int { lock.withLock { _calls } }
            func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
                lock.withLock { _calls += 1 }
                try AudioLimits.checkDuration(605, provider: .meta)
                return ""
            }
        }
        UserDefaults.standard.removeObject(forKey: "dictionaryEntries")
        DictionaryStore().add(term: "WhisperJot")
        defer { UserDefaults.standard.removeObject(forKey: "dictionaryEntries") }

        let engine = CountingEngine()
        let service = EngineTranscriptionService(
            engine: engine
        )
        do {
            _ = try await service.transcribe(
                audioURL: URL(fileURLWithPath: "/dev/null"),
                durationSeconds: 605,
                context: DictationContext()
            )
            XCTFail("expected AudioLimits error")
        } catch TranscriptionError.badRequest(let message) {
            XCTAssertTrue(AudioLimits.isLimitMessage(message))
            XCTAssertEqual(engine.calls, 1, "must not re-encode and retry without keywords on a local size/duration limit")
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }
}
