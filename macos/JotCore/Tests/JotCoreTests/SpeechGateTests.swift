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

    private struct HeldDetector: SpeechDetecting {
        let started = BoundedResult<Void>()
        let release = BoundedResult<Void>()
        func containsSpeech(cafURL: URL) async -> Bool? {
            await started.resolve(())
            await release.wait()
            return nil
        }
    }

    func testEscWhileWaitingCannotReachAnUncooperativeService() async {
        let detector = HeldDetector()
        let counter = Counter()
        let service = SpeechGatedTranscriptionService(
            wrapping: CountingService(counter: counter, text: "late"), detector: detector, enabled: { true }
        )
        let request = Task { [audio] in
            try await service.transcribe(audioURL: audio, durationSeconds: 2, context: DictationContext())
        }
        await detector.started.wait()
        request.cancel()
        await detector.release.resolve(())
        do {
            _ = try await request.value
            XCTFail("Cancelled detector wait continued into batch")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let calls = await counter.calls
        XCTAssertEqual(calls, 0)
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
        XCTAssertEqual(scan.foundSpeech, false)
        XCTAssertEqual(read, samples.count)
    }

    func testScanRequiresValidEvidenceThroughTheFirstHitOrEnd() async {
        func scan(_ values: [Float], expected: Bool?, consumed: Int) async {
            var next = 0
            let samples = [Float](repeating: 0, count: VadManager.chunkSize * values.count)
            let result = await SileroSpeechDetector.scan(samples) { _ in
                defer { next += 1 }
                return values[next]
            }
            XCTAssertEqual(result.foundSpeech, expected, "\(values)")
            XCTAssertEqual(next, consumed)
        }
        await scan([], expected: nil, consumed: 0)
        await scan([-0.0, 0.0, 0.39], expected: false, consumed: 3)
        let invalidScores: [Float] = [
            .nan, -.infinity, -0.001, -Float.ulpOfOne, -Float.zero.nextUp, .infinity, 1.001, Float(1).nextUp,
        ]
        for invalid in invalidScores {
            for index in 0..<3 {
                var scores: [Float] = [0.1, 0.1, 0.1]
                scores[index] = invalid
                await scan(scores, expected: nil, consumed: index + 1)
            }
            await scan([0.4, invalid], expected: true, consumed: 1)
            await scan([1, invalid], expected: true, consumed: 1)
            await scan([invalid, 0.9], expected: nil, consumed: 1)
        }
    }

    func testCancelAtChunkBoundaryDoesNotReadTheRestOrReturnSilence() async {
        let started = BoundedResult<Void>(), release = BoundedResult<Void>()
        let task = Task {
            let samples = [Float](repeating: 0, count: VadManager.chunkSize * 3)
            return await SileroSpeechDetector.scan(samples) { _ in
                await started.resolve(())
                await release.wait()
                return 0.1
            }
        }
        await started.wait()
        task.cancel()
        await release.resolve(())
        let scan = await task.value
        XCTAssertNil(scan.foundSpeech)
        XCTAssertEqual(scan.chunksRead, 1)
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

    func testOnlyCompleteSileroProgramsCanReachTheLoader() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("whisperjot-vad-check-\(UUID().uuidString)", isDirectory: true)
        let bundle = tempDir.appendingPathComponent("silero-vad-unified-256ms-v6.2.1.mlmodelc", isDirectory: true)
        let weights = bundle.appendingPathComponent("weights")
        try FileManager.default.createDirectory(at: weights, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        func check(_ ready: Bool, line: UInt = #line) async {
            XCTAssertEqual(SileroSpeechDetector.isInstalled(at: tempDir), ready, line: line)
            let calls = Counter()
            let detector = SileroSpeechDetector(modelDirectory: tempDir, read: { _, receive in
                try [Float(0)].withUnsafeBufferPointer(receive)
            }, load: { _ in
                await calls.record()
                return { _ in .init(foundSpeech: true, chunksRead: 1, loudest: 1) }
            })
            let verdict = await detector.containsSpeech(cafURL: audio)
            let count = await calls.calls
            XCTAssertEqual(verdict, ready ? true : nil, line: line)
            XCTAssertEqual(count, ready ? 1 : 0, line: line)
        }

        await check(false)
        let coremlData = bundle.appendingPathComponent("coremldata.bin")
        try Data([0x01]).write(to: coremlData)
        await check(false)
        // FluidInference/silero-vad-coreml v6.2.1 model.mil, 2026-12-31.
        // Only this test's spy sees the synthetic files.
        let program = bundle.appendingPathComponent("model.mil")
        let graph = #"program(1.0) { "@model_path/weights/weight.bin" "@model_path/weights/weight.bin" }"#
        try Data(graph.utf8).write(to: program)
        await check(false)
        let file = weights.appendingPathComponent("weight.bin")
        try Data().write(to: file)
        await check(false)
        try Data([1]).write(to: file)
        await check(true)
        let second = weights.appendingPathComponent("other.bin")
        let multiple = "\n " + String(graph.dropLast()) + "\"@model_path/weights/other.bin\" }\n"
        try Data(multiple.utf8).write(to: program)
        await check(false)
        try Data([2]).write(to: second)
        await check(true)
        try Data([2]).write(to: tempDir.appendingPathComponent("outside.bin"))
        for bad in ["", "program(1.0) {}", String(graph.dropLast()),
                    #"program(1.0) { "@model_path/weights/weight.bin }"#,
                    #"program(1.0) { "@model_path/../outside.bin" }"#,
                    #"program(1.0) { "@model_path/weights/" }"#] {
            try Data(bad.utf8).write(to: program)
            await check(false)
        }
        try Data(graph.utf8).write(to: program)
        let partial = weights.appendingPathComponent("weight.bin.partial")
        try Data([0x02]).write(to: partial)
        await check(false)
        try FileManager.default.removeItem(at: partial)
        await check(true)
        try Data().write(to: coremlData)
        await check(false)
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
