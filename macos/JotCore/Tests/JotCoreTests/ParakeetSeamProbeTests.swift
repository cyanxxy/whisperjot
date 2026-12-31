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

import AVFoundation
import FluidAudio
import XCTest
@testable import JotCore

/// Opt-in: the installed Parakeet v3 on generated speech. Downloads nothing.
///
///     JOT_E2E=1 ./macos/scripts/test.sh --filter ParakeetSeamProbeTests
///
/// A token subscriber changes stableTokenFloor at seams in FluidAudio 0.18.5.
/// Compare the actual acceptance path against a plain stream without any
/// subscriptions. The only speech in this probe is synthesized below.
final class ParakeetSeamProbeTests: XCTestCase {
    private static let passages = [
        "The invoice covers thirty years of service and costs four hundred and twenty five dollars. Please send it to Margaret before Friday, the twenty first of March. She asked for three copies, two signed and one blank. The meeting starts at half past nine, not ten, and it should last about forty five minutes. Bring the green notebook, the spare keys and the list of sixteen names.",
        "I walked along the river with a knowledge of the old town, and every bridge had a different sound. Some were stone, some were iron, and one was only rope and wood. We counted seventeen boats, nineteen swans and a single tired heron. Later the rain came down hard, so we waited under the station roof until it passed.",
        "First, open the settings and choose the second option. Then type nineteen eighty four, press return, and wait for the message to appear. If nothing happens after sixty seconds, close the window and start again. Do not change the password, do not restart the computer, and do not unplug the cable while the light is still blinking.",
    ]
    private static let voices = ["Samantha", "Daniel"]

    /// Opt in with an isolated, complete FluidAudio Models directory.
    /// Use the same sample for both recognizers and both boosting modes.
    func testPreparedModelsRecognizeSpeechAndRejectSilenceOffline() async throws {
        guard let path = ProcessInfo.processInfo.environment["JOT_OFFLINE_MODELS"] else {
            throw XCTSkip("Set JOT_OFFLINE_MODELS to a prepared model folder")
        }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let phrase = "Please bring the green notebook to our meeting on Friday morning."
        let speech = FileManager.default.temporaryDirectory.appendingPathComponent("speech-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: speech) }
        try Self.synthesize(phrase, voice: "Samantha", at: speech)
        let quiet = try AppleSpeechTests.writeSilentCAF(seconds: 4)
        defer { try? FileManager.default.removeItem(at: quiet) }
        // Let Core ML compile once on a cold machine. The separate deadline
        // tests exercise the production waiter's shorter fail-open path.
        let detector = SileroSpeechDetector(
            modelDirectory: root.appendingPathComponent(SileroSpeechDetector.directory.lastPathComponent),
            wait: { await SileroSpeechDetector.waitForLoad($0, seconds: 60) }
        )
        for (url, expected) in [(speech, true), (quiet, false), (quiet, false), (speech, true)] {
            let observed = await detector.containsSpeech(cafURL: url)
            XCTAssertEqual(observed, expected)
        }
        let ctc = try await ParakeetVocabulary.loadInstalled(
            from: root.appendingPathComponent(ParakeetVocabulary.directory.lastPathComponent)
        )
        let samples = try GGUFEngine.samples(of: speech)
        let expected = phrase.lowercased().split { !$0.isLetter }
        for variant in ParakeetVariant.allCases {
            let folder = root.appendingPathComponent(ParakeetModel.directory(variant).lastPathComponent)
            let models = try ParakeetModel.loadInstalled(variant, from: folder)
            for boosting in [false, true] {
                let manager = SlidingWindowAsrManager()
                try await manager.loadModels(models)
                if boosting {
                    try await ParakeetVocabulary.configureBoosting(
                        on: manager, terms: ["green notebook", "Friday morning"], ctcModels: ctc
                    )
                }
                let words = try await ParakeetWindowedClip(manager).transcribe(samples)
                XCTAssertEqual(words.lowercased().split { !$0.isLetter }, expected, "\(variant), boosting \(boosting)")
            }
        }
    }

    func testCoveragePreservesTheOriginalWordsAtWindowBoundaries() async throws {
        let models = try await installedModels()
        var compared = 0
        for (index, passage) in Self.passages.enumerated() {
            for voice in Self.voices {
                let speech = try Self.speak(passage, voice: voice)
                for lead in 0..<11 {
                    let samples = [Float](repeating: 0, count: lead * 8_000) + speech
                    let plain = try await Self.decode(samples, models: models)
                    let manager = SlidingWindowAsrManager()
                    try await manager.loadModels(models)
                    let text = try await ParakeetWindowedClip(manager).transcribe(samples)
                    XCTAssertFalse(plain.isEmpty)
                    XCTAssertEqual(text, plain, "passage=\(index) voice=\(voice) lead=\(lead)")
                    compared += 1
                }
            }
        }
        XCTAssertEqual(compared, 66)
    }

    /// One sample too many or too few in the coverage check would send every
    /// live clip to the batch path, silently.
    func testSilenceAndSpeechAcrossExactWindowBoundaries() async throws {
        let models = try await installedModels()
        let speech = try Self.speak(Self.passages[0] + " " + Self.passages[1], voice: "Samantha")
        let longest = Int(SlidingWindowAsrConfig.default.chunkSeconds * 16_000)
        let lengths = [1, 1_279, 1_600, 4_800, 6_400, 8_000, 15_999, 16_000, 16_001, 40_000, 77_777, 127_999,
                       159_999, 160_000, 175_999, longest, longest + 1, 2 * longest - 1, 2 * longest, 2 * longest + 1]
        for length in lengths {
            for samples in [Array(speech.prefix(length)), [Float](repeating: 0, count: length)] {
                XCTAssertEqual(samples.count, length)
                let manager = SlidingWindowAsrManager()
                try await manager.loadModels(models)
                _ = try await ParakeetWindowedClip(manager).transcribe(samples)
            }
        }
    }

    /// The same through the live path, in the chunks the microphone delivers.
    func testLiveSpeechSurvivesMultipleWindows() async throws {
        _ = try await installedModels()
        let speech = try Self.speak(Self.passages[0] + " " + Self.passages[1], voice: "Samantha").map { Int16(clamping: Int($0 * 32_768)) }
        let longest = Int(SlidingWindowAsrConfig.default.chunkSeconds * 16_000)
        let suite = "parakeet-probe-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for length in [24_000, 80_123, longest, longest + 1, 16_000 * 15, longest * 2 + 1] {
            guard speech.count >= length else { return XCTFail("The synthetic phrase is too short") }
            let stats = LiveStats(provider: .parakeet, defaults: defaults)
            let before = stats.attempts
            let transcriber = ParakeetLiveTranscriber(variant: .v3, biasTerms: [], replacementRules: { [] }, stats: stats)
            try await transcriber.begin()
            for start in stride(from: 0, to: length, by: 1_600) {
                speech[start..<min(start + 1_600, length)].withUnsafeBytes { transcriber.enqueue(Data($0)) }
            }
            let result = await transcriber.finish(deadline: 30, framesWritten: Int64(length))
            XCTAssertNotNil(result, "\(length) samples")
            XCTAssertEqual(stats.attempts - before, 1)
        }
    }

    private func installedModels() async throws -> AsrModels {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_E2E"] == "1", "opt-in: set JOT_E2E=1")
        try XCTSkipUnless(ParakeetModel.isInstalled(.v3), "Parakeet v3 is not downloaded")
        try await ParakeetRuntime.shared.prewarm(.v3)
        let models = await ParakeetRuntime.shared.models(for: .v3)
        return try XCTUnwrap(models)
    }

    private static func decode(_ samples: [Float], models: AsrModels) async throws -> String {
        let manager = SlidingWindowAsrManager()
        try await manager.loadModels(models)
        try await manager.startStreaming()
        for start in stride(from: 0, to: samples.count, by: 16_000) {
            let part = Array(samples[start..<min(start + 16_000, samples.count)])
            await manager.streamAudio(try XCTUnwrap(buffer(part)))
        }
        let text = try await manager.finish()
        await manager.cancel()
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func buffer(_ samples: [Float]) -> sending AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        channel[0].update(from: samples, count: samples.count)
        return buffer
    }

    static func speak(_ text: String, voice: String) throws -> [Float] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("seam-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try synthesize(text, voice: voice, at: url)
        return try GGUFEngine.samples(of: url)
    }

    private static func synthesize(_ text: String, voice: String, at url: URL) throws {
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", voice, "-o", url.path, "--data-format=LEI16@16000", text]
        try say.run()
        say.waitUntilExit()
        XCTAssertEqual(say.terminationStatus, 0)
    }
}
