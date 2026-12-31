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

import Foundation

/// Result of a completed (or stopped) capture.
public struct AudioCaptureResult: Equatable, Sendable {
    public var framesWritten: Int64
    public var durationSeconds: Double
    /// Seconds-from-start positions where an engine rebuild left a seam — a mic
    /// switch, or a configuration change on the same mic. Nothing was recorded
    /// between the notice and the rebuilt engine's first buffer.
    public var gapMarkers: [Double]
    /// A real input buffer was lost before the first successful write.
    var lostOpeningAudio = false
    /// The first-buffer watchdog rebuilt the microphone before anything was
    /// saved. Only a fact: whether the user was already speaking depends on the
    /// cue they were given (`lostOpening(cueWaitedForAudio:)`).
    var restartedBeforeAudio = false
    /// Peak metered level (same 0…1 scale as `onLevel`). Distinguishes "held the
    /// key in silence" from "spoke but transcription came back empty" (F9a vs F9b).
    public var peakLevel: Float
    /// False when NOTHING measured this session's loudness — no metered buffer,
    /// no written buffer. Callers must then assume speech and upload: a wasted
    /// round-trip costs a fraction of a cent, a discarded session costs the words.
    public var peakIsTrustworthy: Bool

    public init(
        framesWritten: Int64,
        durationSeconds: Double,
        gapMarkers: [Double] = [],
        peakLevel: Float = 1.0,
        peakIsTrustworthy: Bool = true
    ) {
        self.framesWritten = framesWritten
        self.durationSeconds = durationSeconds
        self.gapMarkers = gapMarkers
        self.peakLevel = peakLevel
        self.peakIsTrustworthy = peakIsTrustworthy
    }

    /// Whether words said at the start may be missing from the recording.
    func lostOpening(cueWaitedForAudio: Bool) -> Bool {
        lostOpeningAudio || (restartedBeforeAudio && !cueWaitedForAudio)
    }
}

/// Seam for the coordinator so it can be tested headless with a fake recorder.
///
/// `Sendable` because the coordinator genuinely uses a capture from more than
/// one isolation domain, and has to: it is built and started on the main actor,
/// its callbacks fire on the tap thread and the write queue, and `stop()` is
/// awaited off the main actor on purpose — the HAL drain it performs takes tens
/// to hundreds of milliseconds and must not freeze the UI (`finalizeSession`).
/// A conformer therefore owns its own synchronization; `AudioCaptureEngine`
/// documents how it does that under "Threading".
public protocol AudioCapturing: AnyObject, Sendable {
    /// ~30Hz RMS level in 0…1, delivered on an arbitrary queue.
    var onLevel: (@Sendable (Float) -> Void)? { get set }
    /// Fired when the input device changed mid-recording (informational).
    var onDeviceChange: (@Sendable (String) -> Void)? { get set }
    /// Fired once when disk writes fail persistently (F22) — captured audio up to
    /// that point is preserved; the coordinator should finalize early.
    var onWriteFailure: (@Sendable () -> Void)? { get set }
    /// Fired once when the engine dies mid-recording and cannot be revived
    /// (rebuild failed, or the reconnect circuit breaker tripped). Captured
    /// audio up to the seam is preserved; the coordinator should finalize with
    /// what exists — a pill that keeps "listening" while nothing records is the
    /// worst kind of word loss. The message describes the cause for the user.
    var onEngineDied: (@Sendable (String) -> Void)? { get set }
    /// Starts the engine and begins writing CAF to `url` immediately.
    ///
    /// `pcmSink`, when non-nil, receives every converted buffer as raw bytes in
    /// `targetFormat` — 16kHz mono Int16 little-endian, which is byte-for-byte
    /// what the Live API's WebSocket wants. It fires AFTER the CAF write has
    /// succeeded, so "audio is on disk before any network I/O begins" holds
    /// per-chunk, not merely per-session.
    ///
    /// **The sink must not block and must not await.** It runs on the serial
    /// write queue that owns conversion, the file handle, the frame counter and
    /// the waiter that `stop()` parks on — blocking it does not just slow the
    /// network, it hangs finalization.
    ///
    /// Passed into `start` rather than exposed as a settable property on purpose:
    /// `captureTrailingSpeech` reassigns `onLevel` mid-session, and that
    /// reassignment already starved the noise estimator once. A sink a second
    /// code path can re-point is a proven footgun in this codebase.
    func start(writingTo url: URL, pcmSink: (@Sendable (Data) -> Void)?) throws
    /// Stops and finalizes the file, first draining the HAL's in-flight buffer
    /// so the tail of the last word is not discarded. Safe to call once.
    func stop() async -> AudioCaptureResult
}

extension AudioCapturing {
    /// For the callers that only ever want a file — onboarding's mic check and
    /// every non-live dictation. Implementers still have to handle the sink.
    public func start(writingTo url: URL) throws {
        try start(writingTo: url, pcmSink: nil)
    }
}
