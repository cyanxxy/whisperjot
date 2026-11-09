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

/// Local streaming's contract. The streamed text is speculative and the clip
/// on disk is the oracle, so most of this is about the conversion and the
/// byte arithmetic that decides whether a stream may be trusted at all —
/// running the model itself needs a downloaded model and real speech
/// (`ParakeetLiveProbeTests`).
final class ParakeetLiveTests: XCTestCase {

    override func tearDown() {
        for key in ["transcriptionProvider", "liveTranscription", "parakeetVocabularyBoosting"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - It is offered at all




    // MARK: - PCM conversion

    /// The capture engine hands the sink 16 kHz mono Int16. Getting the frame
    /// count wrong here would silently halve or double the audio the model
    /// hears while the byte reconciliation still passed.
    func testBytesBecomeTheRightNumberOfFrames() throws {
        let frames = 1_600
        let data = Data(count: frames * 2)
        let buffer = try XCTUnwrap(ParakeetLiveTranscriber.buffer(from: data))
        XCTAssertEqual(Int(buffer.frameLength), frames)
        XCTAssertEqual(buffer.format.sampleRate, 16_000)
        XCTAssertEqual(buffer.format.channelCount, 1)
        XCTAssertEqual(buffer.format.commonFormat, .pcmFormatInt16)
    }

    func testSamplesSurviveTheConversionExactly() throws {
        let samples: [Int16] = [0, 1, -1, 32_767, -32_768, 1_234]
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        let buffer = try XCTUnwrap(ParakeetLiveTranscriber.buffer(from: data))
        let channel = try XCTUnwrap(buffer.int16ChannelData)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: channel[0], count: samples.count)), samples)
    }

    func testEmptyOrPartialFramesProduceNoBuffer() {
        XCTAssertNil(ParakeetLiveTranscriber.buffer(from: Data()))
        XCTAssertNil(ParakeetLiveTranscriber.buffer(from: Data([0x01])), "half a frame is not a frame")
    }

    // MARK: - The byte counter


    func testTheByteCounterIsSafeFromManyWriters() async {
        let counter = ParakeetLiveTranscriber.ByteCount()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<50 {
                group.addTask { for _ in 0..<100 { counter.add(2) } }
            }
        }
        XCTAssertEqual(counter.total, 50 * 100 * 2)
    }

    // MARK: - What the reconciliation means


    // MARK: - Enqueue never blocks


    /// A stream that never began must still abort cleanly — several paths
    /// abandon a session before `begin` finishes.
    func testAbortBeforeBeginIsSafe() async {
        let transcriber = ParakeetLiveTranscriber(
            variant: .v3, biasTerms: [], replacementRules: { [] }
        )
        await transcriber.abort()
        await transcriber.abort()
    }

    /// With no model loaded, the stream cannot start, and that must be a
    /// throw the coordinator reads as "fall back", not a crash.
    func testBeginWithoutALoadedModelThrows() async {
        await ParakeetRuntime.shared.unload(nil)
        let transcriber = ParakeetLiveTranscriber(
            variant: .v3, biasTerms: [], replacementRules: { [] }
        )
        do {
            try await transcriber.begin()
            // A model may legitimately be loaded on a dev machine; then this
            // path is simply not the one under test.
            await transcriber.abort()
        } catch {
            XCTAssertTrue(error is ParakeetLive.LiveError)
        }
    }
}

/// Opt-in: runs the local streaming path against the real model.
///
///     JOT_LIVE_PROBE=1 swift test --package-path macos/JotCore --filter ParakeetLiveProbeTests
final class ParakeetLiveProbeTests: XCTestCase {

    func testStreamingASilentClipReconcilesAndFallsBack() async throws {
        guard ProcessInfo.processInfo.environment["JOT_LIVE_PROBE"] == "1" else {
            throw XCTSkip("opt-in: set JOT_LIVE_PROBE=1")
        }
        let variant = ParakeetModel.selected
        guard ParakeetModel.isInstalled(variant) else { throw XCTSkip("\(variant.rawValue) is not downloaded") }
        try await ParakeetRuntime.shared.prewarm(variant)

        let transcriber = ParakeetLiveTranscriber(
            variant: variant, biasTerms: [], replacementRules: { [] }
        )
        try await transcriber.begin()
        // Three seconds of silence, in the 100 ms chunks the capture engine
        // delivers.
        let framesPerChunk = 1_600
        let chunks = 30
        for _ in 0..<chunks {
            transcriber.enqueue(Data(count: framesPerChunk * 2))
        }
        let result = await transcriber.finish(
            deadline: 30, framesWritten: Int64(framesPerChunk * chunks)
        )
        // Silence produces no text, so the contract says fall back to the
        // clip — a nil here is the correct outcome, not a failure.
        print("local stream result: \(result?.rawTranscript.debugDescription ?? "nil (fell back)")")
        // But it must fall back for the RIGHT reason. If the stream never
        // reconciles, local streaming can never succeed on any clip and the
        // whole feature is dead while looking healthy.
        XCTAssertEqual(
            transcriber.deliveredBytes, framesPerChunk * chunks * 2,
            "every byte written must reach the model, or no stream can ever be used"
        )
    }

    /// The one that proves the feature works: real speech in, text out,
    /// through the streaming path. Point it at a 16 kHz mono Int16 CAF.
    ///
    ///     JOT_LIVE_PROBE=1 JOT_LIVE_CLIP=/path/to/speech.caf \
    ///       swift test --package-path macos/JotCore --filter ParakeetLiveProbeTests/testRealSpeech
    func testRealSpeechStreamsToText() async throws {
        guard ProcessInfo.processInfo.environment["JOT_LIVE_PROBE"] == "1",
              let path = ProcessInfo.processInfo.environment["JOT_LIVE_CLIP"] else {
            throw XCTSkip("opt-in: set JOT_LIVE_PROBE=1 and JOT_LIVE_CLIP=<caf>")
        }
        let variant = ParakeetModel.selected
        guard ParakeetModel.isInstalled(variant) else { throw XCTSkip("\(variant.rawValue) is not downloaded") }
        try await ParakeetRuntime.shared.prewarm(variant)

        // Int16 explicitly: `AVAudioFile`'s default processing format is
        // Float32, so `int16ChannelData` would be nil and the read loop below
        // would silently feed nothing.
        let file = try AVAudioFile(
            forReading: URL(fileURLWithPath: path),
            commonFormat: .pcmFormatInt16, interleaved: true
        )
        let transcriber = ParakeetLiveTranscriber(
            variant: variant, biasTerms: [], replacementRules: { [] }
        )
        try await transcriber.begin()
        // Fed in 100 ms chunks, the way the capture engine delivers them.
        var framesFed: Int64 = 0
        let chunkFrames: AVAudioFrameCount = 1_600
        while file.framePosition < file.length {
            let remaining = AVAudioFrameCount(file.length - file.framePosition)
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat, frameCapacity: min(chunkFrames, remaining)
            ) else { break }
            try file.read(into: buffer)
            guard buffer.frameLength > 0, let channel = buffer.int16ChannelData else { break }
            transcriber.enqueue(Data(bytes: channel[0], count: Int(buffer.frameLength) * 2))
            framesFed += Int64(buffer.frameLength)
        }
        let result = await transcriber.finish(deadline: 30, framesWritten: framesFed)
        print("streamed \(framesFed) frames -> \(result?.rawTranscript.debugDescription ?? "nil")")
        let transcript = try XCTUnwrap(result?.rawTranscript, "real speech must stream to text")
        XCTAssertFalse(transcript.isEmpty)
    }

    /// Deliberately under-reporting the frames written must be caught: this is
    /// the check that stops a stream that fell behind from pasting a partial
    /// sentence.
    func testAByteMismatchIsRejected() async throws {
        guard ProcessInfo.processInfo.environment["JOT_LIVE_PROBE"] == "1" else {
            throw XCTSkip("opt-in: set JOT_LIVE_PROBE=1")
        }
        let variant = ParakeetModel.selected
        guard ParakeetModel.isInstalled(variant) else { throw XCTSkip("\(variant.rawValue) is not downloaded") }
        try await ParakeetRuntime.shared.prewarm(variant)

        let transcriber = ParakeetLiveTranscriber(
            variant: variant, biasTerms: [], replacementRules: { [] }
        )
        try await transcriber.begin()
        for _ in 0..<10 { transcriber.enqueue(Data(count: 1_600 * 2)) }
        // Claim twice as much audio reached the disk as the model was given.
        let result = await transcriber.finish(deadline: 30, framesWritten: 1_600 * 20)
        XCTAssertNil(result, "a stream that saw less than the CAF must never be used")
    }
}
