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

/// Meta's request is built from the published reference (2026-09), not from a
/// probe, so these pin the shape exactly as documented: anything that drifts
/// from it fails here rather than as a 400 on someone's dictation.
final class MetaTranscriptionTests: XCTestCase {

    override func tearDown() {
        for key in ["transcriptionProvider", "liveTranscription"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        KeychainStore.resetMemory()
    }

    // MARK: - WAV

    func testWAVHeaderIsCanonicalMonoPCM16() {
        let pcm = Data([0x01, 0x00, 0xFF, 0x7F])
        let wav = WAVEncoder.wav(pcm: pcm, sampleRate: 16_000)
        XCTAssertEqual(wav.count, 44 + pcm.count)
        XCTAssertEqual(String(data: wav[0..<4], encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: wav[8..<16], encoding: .ascii), "WAVEfmt ")
        XCTAssertEqual(String(data: wav[36..<40], encoding: .ascii), "data")
        func u32(_ at: Int) -> UInt32 { wav[at..<at + 4].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } }
        func u16(_ at: Int) -> UInt16 { wav[at..<at + 2].withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) } }
        XCTAssertEqual(u32(4), UInt32(36 + pcm.count), "RIFF size")
        XCTAssertEqual(u16(20), 1, "WAVE_FORMAT_PCM, not extensible")
        XCTAssertEqual(u16(22), 1, "mono")
        XCTAssertEqual(u32(24), 16_000)
        XCTAssertEqual(u32(28), 32_000, "byte rate")
        XCTAssertEqual(u16(32), 2, "block align")
        XCTAssertEqual(u16(34), 16, "bits per sample")
        XCTAssertEqual(u32(40), UInt32(pcm.count))
        XCTAssertEqual(wav.suffix(pcm.count), pcm)
    }

    /// The capture format (16 kHz mono Int16 CAF) re-wraps sample for sample.
    func testCaptureCAFBecomesWAVWithEverySample() throws {
        let url = try makeCAF(sampleRate: 16_000, frames: 1_600)
        let wav = try WAVEncoder.encode(cafURL: url)
        XCTAssertEqual(wav.count, 44 + 1_600 * 2)
        let samples = wav.suffix(1_600 * 2).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        XCTAssertEqual(samples[0], 0)
        XCTAssertEqual(samples[100], 100)
        XCTAssertEqual(samples[1_599], 1_599)
    }

    func testRatesMetaDoesNotTakeAreRefusedNotResampled() throws {
        let url = try makeCAF(sampleRate: 44_100, frames: 100)
        XCTAssertThrowsError(try WAVEncoder.encode(cafURL: url)) { error in
            XCTAssertEqual(error as? WAVEncoder.EncodeError, .unsupportedFormat(sampleRate: 44_100, channels: 1))
        }
    }

    private func makeCAF(sampleRate: Double, frames: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("meta-\(UUID().uuidString).caf")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames { buffer.int16ChannelData![0][i] = Int16(i) }
        try file.write(from: buffer)
        return url
    }

    // MARK: - Request

    func testSettingsAreTheDocumentedPushToTalkRequest() {
        let settings = MetaClient.requestSettings(model: "muse-voice-transcribe-1.0", keywords: ["Jot", "Gemini"])
        XCTAssertEqual(settings["model"] as? String, "muse-voice-transcribe-1.0")
        XCTAssertEqual(settings["audioEncoding"] as? String, "WAV")
        XCTAssertEqual(settings["mode"] as? String, "PUSH_TO_TALK")
        XCTAssertEqual(settings["keywords"] as? [String], ["Jot", "Gemini"])
        // Omitted = automatic language detection, as on the Gemini path.
        XCTAssertNil(settings["languageBias"])
    }

    func testNoKeywordsMeansNoKeywordsField() {
        XCTAssertNil(MetaClient.requestSettings(model: "m", keywords: [])["keywords"])
    }

    func testMultipartCarriesTheSettingsThenTheAudio() throws {
        let wav = Data("WAVBYTES".utf8)
        let body = try MetaClient.multipartBody(
            settings: MetaClient.requestSettings(model: "m", keywords: []), wav: wav, boundary: "B"
        )
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("--B\r\nContent-Disposition: form-data; name=\"request\"\r\nContent-Type: application/json\r\n\r\n{"))
        XCTAssertTrue(text.contains("\"audioEncoding\":\"WAV\""))
        XCTAssertTrue(text.contains("--B\r\nContent-Disposition: form-data; name=\"audio\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\nWAVBYTES\r\n"))
        XCTAssertTrue(text.hasSuffix("--B--\r\n"))
    }

    // MARK: - Response

    func testTranscriptIsReadFromTheBufferedResponse() throws {
        let body = Data(#"{"sessionId":"s","transcript":"hello there","audioDurationMs":1200,"turns":[]}"#.utf8)
        XCTAssertEqual(try MetaClient.extractTranscript(from: body), "hello there")
    }

    /// Silence is an answer: it goes down the empty-transcript path.
    func testEmptyTranscriptIsNotAnError() throws {
        let body = Data(#"{"sessionId":"s","transcript":"","audioDurationMs":900,"turns":[]}"#.utf8)
        XCTAssertEqual(try MetaClient.extractTranscript(from: body), "")
    }

    func testUnparseableResponseIsRetryableNotSilence() {
        XCTAssertThrowsError(try MetaClient.extractTranscript(from: Data("<html>".utf8))) { error in
            XCTAssertEqual(error as? TranscriptionError, .network("unparseable transcribe response"))
        }
    }

    // MARK: - Errors

    func testStatusesMapOntoTheFailureMatrix() {
        func map(_ status: Int, _ body: String = "{}") -> TranscriptionError {
            MetaClient.httpError(status: status, data: Data(body.utf8), model: "m")
        }
        XCTAssertEqual(map(401), .auth)
        XCTAssertEqual(map(403), .auth)
        XCTAssertEqual(map(400, #"{"error":{"message":"Invalid API key","type":"auth"}}"#), .auth)
        XCTAssertEqual(map(400, #"{"error":{"message":"audio exceeds 10 minutes","type":"invalid_request"}}"#),
                       .badRequest("audio exceeds 10 minutes"))
        XCTAssertEqual(map(413), .badRequest("http_413"))
        XCTAssertEqual(map(402, #"{"error":{"message":"Insufficient balance","type":"billing_error"}}"#), .rateLimitedDaily,
                       "a billing wall does not clear by waiting")
        XCTAssertEqual(map(404, #"{"message":"unknown model"}"#), .modelUnavailable(model: "m", detail: "unknown model"))
        // Concurrency / hourly caps clear on their own: the queue retries.
        XCTAssertEqual(map(429), .rateLimitedTransient)
        XCTAssertEqual(map(500), .network("http_500"))
        XCTAssertEqual(map(503), .network("http_503"))
    }

    // MARK: - Settings

    func testGeminiStaysTheDefaultAndUnknownValuesFallBackToIt() {
        let settings = SettingsStore()
        XCTAssertEqual(settings.transcriptionProvider, .gemini)
        UserDefaults.standard.set("whisper", forKey: "transcriptionProvider")
        XCTAssertEqual(settings.transcriptionProvider, .gemini)
        settings.setTranscriptionProvider(.meta)
        XCTAssertEqual(settings.transcriptionProvider, .meta)
    }

    func testChoosingTheServiceAnnouncesItself() {
        let posted = expectation(description: "gtSettingDidChange(transcriptionProvider)")
        let observer = NotificationCenter.default.addObserver(forName: .gtSettingDidChange, object: nil, queue: nil) { note in
            if note.object as? String == "transcriptionProvider" { posted.fulfill() }
        }
        SettingsStore().setTranscriptionProvider(.meta)
        wait(for: [posted], timeout: 1)
        NotificationCenter.default.removeObserver(observer)
    }

    /// Live is Gemini's Live API: on Meta it must stand down, not stream
    /// audio to Google while the user believes Meta is transcribing.
    func testLiveStandsDownWhenMetaTranscribes() {
        let settings = SettingsStore()
        settings.setLiveTranscription(true)
        XCTAssertTrue(settings.liveTranscriptionActive)
        settings.setTranscriptionProvider(.meta)
        XCTAssertFalse(settings.liveTranscriptionActive)
    }

    func testSetupAsksForTheChosenServicesKey() {
        let settings = SettingsStore()
        KeychainStore.recordPresence(true, .gemini)
        KeychainStore.recordPresence(false, .meta)
        XCTAssertTrue(settings.hasTranscriptionKey)
        settings.setTranscriptionProvider(.meta)
        XCTAssertFalse(settings.hasTranscriptionKey)
        XCTAssertEqual(SetupGap.apiKey.message, "Add your Meta Muse API key in Settings → Transcription")
    }

    func testEachServiceKeepsItsOwnKeyInMemory() {
        KeychainStore.remember(key: "g-1", .gemini)
        KeychainStore.recordUnreadable(.meta)
        XCTAssertEqual(KeychainStore.loadAPIKey(.gemini), "g-1")
        XCTAssertNil(KeychainStore.loadAPIKey(.meta))
        XCTAssertTrue(KeychainStore.isSavedKeyUnreadable(.meta))
        XCTAssertFalse(KeychainStore.isSavedKeyUnreadable(.gemini))
        XCTAssertNotEqual(
            KeychainStore.presenceQuery(.meta, dataProtection: false)[kSecAttrAccount as String] as? String,
            KeychainStore.presenceQuery(.gemini, dataProtection: false)[kSecAttrAccount as String] as? String
        )
    }

    // MARK: - Routing

    func testEachDictationGoesToTheServiceChosenAtThatMoment() async throws {
        let router = RoutingTranscriptionService(gemini: Named(id: "gemini"), others: [.meta: Named(id: "meta")])
        let url = URL(fileURLWithPath: "/dev/null")
        var context = DictationContext()
        context.provider = .gemini
        var result = try await router.transcribe(audioURL: url, durationSeconds: 1, context: context)
        XCTAssertEqual(result.modelID, "gemini")
        context.provider = .meta
        result = try await router.transcribe(audioURL: url, durationSeconds: 1, context: context)
        XCTAssertEqual(result.modelID, "meta")
        context.provider = .parakeet
        do {
            _ = try await router.transcribe(audioURL: url, durationSeconds: 1, context: context)
            XCTFail("An unavailable service must never fall back to Gemini")
        } catch TranscriptionError.modelUnavailable(let model, _) {
            XCTAssertEqual(model, "parakeet")
        }
    }

    private struct Named: TranscriptionServicing {
        let id: String
        func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
            TranscriptionResult(rawTranscript: id, cleanedTranscript: id, modelID: id)
        }
    }
}
