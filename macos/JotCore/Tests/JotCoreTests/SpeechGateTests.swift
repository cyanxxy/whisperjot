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

import FluidAudio
import XCTest
@testable import JotCore

/// The speech gate's contract: only a verdict of `false` stops a dictation.
/// Everything else — an unavailable detector, a detector that threw, the
/// setting off — must leave the pipeline exactly as it was, because the cost
/// of a wrong discard is the user's words and the cost of a wrong send is a
/// fraction of a cent.
final class SpeechGateTests: XCTestCase {

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "speechGate")
    }

    // MARK: - Fakes

    private struct FixedDetector: SpeechDetecting {
        let verdict: Bool?
        func containsSpeech(cafURL: URL) async -> Bool? { verdict }
    }

    private actor Counter {
        private(set) var calls = 0
        func record() { calls += 1 }
    }

    private struct CountingService: TranscriptionServicing {
        let counter: Counter
        let text: String

        func transcribe(
            audioURL: URL, durationSeconds: Double, context: DictationContext
        ) async throws -> TranscriptionResult {
            await counter.record()
            return TranscriptionResult(rawTranscript: text, cleanedTranscript: text, modelID: "fake")
        }
    }

    private func gate(
        _ verdict: Bool?, enabled: Bool = true, counter: Counter
    ) -> SpeechGatedTranscriptionService {
        SpeechGatedTranscriptionService(
            wrapping: CountingService(counter: counter, text: "hello"),
            detector: FixedDetector(verdict: verdict),
            enabled: { enabled }
        )
    }

    private let audio = URL(fileURLWithPath: "/tmp/does-not-need-to-exist.caf")

    private func transcribe(_ service: some TranscriptionServicing) async throws -> TranscriptionResult {
        try await service.transcribe(audioURL: audio, durationSeconds: 2, context: DictationContext())
    }

    // MARK: - The one case that stops a dictation

    func testNoSpeechThrowsAndNeverReachesTheService() async {
        let counter = Counter()
        do {
            _ = try await transcribe(gate(false, counter: counter))
            XCTFail("a clip with no speech must not be transcribed")
        } catch {
            XCTAssertEqual(error as? TranscriptionError, .noSpeech)
        }
        let calls = await counter.calls
        XCTAssertEqual(calls, 0, "nothing may be sent once the detector says no speech")
    }

    // MARK: - Everything else passes through

    func testSpeechIsTranscribed() async throws {
        let counter = Counter()
        let result = try await transcribe(gate(true, counter: counter))
        XCTAssertEqual(result.cleanedTranscript, "hello")
        let calls = await counter.calls
        XCTAssertEqual(calls, 1)
    }

    /// nil is "cannot say" — a missing model, a first-run download, a throw.
    func testUndecidedDetectorFailsOpen() async throws {
        let counter = Counter()
        let result = try await transcribe(gate(nil, counter: counter))
        XCTAssertEqual(result.cleanedTranscript, "hello")
        let calls = await counter.calls
        XCTAssertEqual(calls, 1, "a detector that cannot say must gate nothing")
    }

    /// The user pressed Retry: they know there is speech in it.
    func testARecordingAskedForAgainIsNotRefusedAgain() async throws {
        let counter = Counter()
        var context = DictationContext()
        context.wasAskedForAgain = true
        _ = try await gate(false, counter: counter).transcribe(audioURL: audio, durationSeconds: 2, context: context)
        let calls = await counter.calls
        XCTAssertEqual(calls, 1)
    }

    func testDisabledGateDoesNotEvenAskTheDetector() async throws {
        let counter = Counter()
        // Verdict `false` would discard if the gate were on.
        let result = try await transcribe(gate(false, enabled: false, counter: counter))
        XCTAssertEqual(result.cleanedTranscript, "hello")
        let calls = await counter.calls
        XCTAssertEqual(calls, 1)
    }

    // MARK: - Reading the clip

    func testScanStopsAtTheFirstSpeech() async {
        let samples = [Float](repeating: 0, count: VadManager.chunkSize * 10)
        var heard: [Float] = [0.1, 0.2, 0.9]
        let scan = await SileroSpeechDetector.scan(samples) { _ in heard.removeFirst() }
        XCTAssertEqual(scan, .init(foundSpeech: true, chunksRead: 3, loudest: 0.9))
    }

    /// "No speech" discards the dictation, so it may only be said once every
    /// sample was read, the short chunk at the end included.
    func testScanReadsAQuietClipToTheEnd() async {
        let samples = [Float](repeating: 0, count: VadManager.chunkSize * 3 + 10)
        var read = 0
        let scan = await SileroSpeechDetector.scan(samples) { chunk in
            read += chunk.count
            return 0.3
        }
        XCTAssertFalse(scan.foundSpeech)
        XCTAssertEqual(read, samples.count)
    }

    // MARK: - Local model presence (no unsolicited downloads)

    func testUninstalledDetectorReturnsNilWithoutDownloading() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("whisperjot-vad-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        XCTAssertFalse(SileroSpeechDetector.isInstalled(at: tempDir))
        let detector = SileroSpeechDetector(modelDirectory: tempDir)
        let verdict = await detector.containsSpeech(cafURL: audio)
        XCTAssertNil(verdict)
        // Must not create or download anything into the empty cache directory.
        let contents = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertTrue(contents.isEmpty, "dictation path must never download Silero VAD")
    }

    func testIsInstalledRequiresCoreMLDataAndNoPartials() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("whisperjot-vad-check-\(UUID().uuidString)", isDirectory: true)
        let bundle = tempDir.appendingPathComponent("silero-vad-unified-256ms-v6.2.1.mlmodelc", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        XCTAssertFalse(SileroSpeechDetector.isInstalled(at: tempDir))

        let coremlData = bundle.appendingPathComponent("coremldata.bin")
        try Data([0x01]).write(to: coremlData)
        XCTAssertTrue(SileroSpeechDetector.isInstalled(at: tempDir))

        let partial = bundle.appendingPathComponent("weights.partial")
        try Data([0x02]).write(to: partial)
        XCTAssertFalse(SileroSpeechDetector.isInstalled(at: tempDir))
    }

    // MARK: - The queue's view of it

    /// A recovered recording from a crashed process has never been gated, so
    /// this is reachable there. It must fail the row, not drop it: the
    /// recording is the user's and a Retry has to still exist.
    func testRetryQueueFailsTheRowRatherThanDiscardingIt() {
        let disposition = RetryDisposition.classify(TranscriptionError.noSpeech, online: true)
        guard case .permanent(let code, _) = disposition else {
            return XCTFail("expected a permanent disposition, got \(disposition)")
        }
        XCTAssertEqual(code, "no_speech")
    }
}
