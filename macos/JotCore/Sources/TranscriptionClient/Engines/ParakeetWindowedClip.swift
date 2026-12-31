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
import Foundation

/// The calls this app makes on FluidAudio's sliding-window decoder.
///
/// A seam because its failures cannot be provoked from outside: a window whose
/// prediction throws is counted, logged and skipped, and `finish()` returns the
/// remaining words (`SlidingWindowAsrManager.swift`, 0.18.5, read 2026-12-31).
protocol ParakeetWindows: Actor {
    nonisolated var chunkFrames: Int { get }
    var transcriptionUpdates: AsyncStream<SlidingWindowTranscriptionUpdate> { get }
    func open() async throws
    /// 16 kHz mono.
    func feed(_ samples: [Float]) throws
    func finish() async throws -> String
    func cancel() async
}

extension SlidingWindowAsrManager: ParakeetWindows {
    nonisolated var chunkFrames: Int { Int(SlidingWindowAsrConfig.default.chunkSeconds * 16_000) }

    func open() async throws {
        try await startStreaming()
    }

    /// Float32 because `AudioConverter.resampleBuffer` copies its own target
    /// format sample for sample. Any other format goes through an
    /// `AVAudioConverter`, which can fail and drop the buffer (0.18.5, read
    /// 2026-12-31).
    func feed(_ samples: [Float]) throws {
        guard !samples.isEmpty, let count = AVAudioFrameCount(exactly: samples.count),
              let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              format.commonFormat == .pcmFormatFloat32, !format.isInterleaved,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              let channel = buffer.floatChannelData
        else { throw ParakeetWindowedClip.Incomplete() }
        buffer.frameLength = count
        channel[0].update(from: samples, count: samples.count)
        streamAudio(buffer)
    }
}

/// One recognition, with a single consumer for all window receipts. In
/// FluidAudio 0.18.5 processWindow emits one transcription update for
/// every successful center and none for a skipped one. A token subscriber
/// also changes the words the next window can correct (stableTokenFloor).
/// See verification/watchdog for the source checks and real speech replay.
actor ParakeetWindowedClip {
    struct Incomplete: Error {}
    private enum Phase { case new, opening, ready, writing, finishing, done, cancelled }
    private var phase = Phase.new
    private let windows: any ParakeetWindows
    private var counter: Task<Int, Never>?
    private var frames = 0

    init(_ windows: any ParakeetWindows) { self.windows = windows }

    func open() async throws -> AsyncStream<SlidingWindowTranscriptionUpdate> {
        guard phase == .new, windows.chunkFrames > 0 else { throw Incomplete() }
        phase = .opening
        let input = await windows.transcriptionUpdates
        guard phase == .opening else { throw CancellationError() }
        let (previews, output) = AsyncStream<SlidingWindowTranscriptionUpdate>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        counter = Task {
            defer { output.finish() }
            var completed = 0
            for await update in input {
                completed += 1
                output.yield(update)
            }
            return completed
        }
        do {
            try Task.checkCancellation()
            try await windows.open()
            guard phase == .opening, !Task.isCancelled else { throw CancellationError() }
            phase = .ready
            return previews
        } catch {
            await cancel()
            throw error
        }
    }

    func feed(_ samples: [Float]) async throws {
        guard phase == .ready, !samples.isEmpty else { throw Incomplete() }
        phase = .writing
        do {
            try Task.checkCancellation()
            try await windows.feed(samples)
            guard phase == .writing, !Task.isCancelled else { throw CancellationError() }
            frames += samples.count
            phase = .ready
        } catch {
            await cancel()
            throw error
        }
    }

    func finish() async throws -> String {
        guard phase == .ready, let counter else { throw Incomplete() }
        phase = .finishing
        do {
            try Task.checkCancellation()
            guard frames > 0 else { throw Incomplete() }
            let text = try await windows.finish()
            // finish joins recognition but leaves the update stream open.
            // cancel closes that stream. Its buffered updates must drain
            // normally (Swift AsyncStream.Continuation.finish, 2026-12-31).
            await windows.cancel()
            let completed = await counter.value
            guard phase == .finishing, !Task.isCancelled else { throw CancellationError() }
            guard completed == 1 + (frames - 1) / windows.chunkFrames else { throw Incomplete() }
            phase = .done
            self.counter = nil
            return text
        } catch {
            await cancel()
            throw error
        }
    }

    func cancel() async {
        guard phase != .done else { return }
        phase = .cancelled
        counter?.cancel()
        await windows.cancel()
        _ = await counter?.value
        counter = nil
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        try await withTaskCancellationHandler {
            _ = try await open()
            // Limit each PCM allocation to one second of mono audio.
            for start in stride(from: 0, to: samples.count, by: 16_000) {
                try await feed(Array(samples[start..<min(start + 16_000, samples.count)]))
            }
            return try await finish().trimmingCharacters(in: .whitespacesAndNewlines)
        } onCancel: {
            Task { await self.cancel() }
        }
    }
}
