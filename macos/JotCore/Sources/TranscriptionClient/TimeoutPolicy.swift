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

/// The single source of truth for every network deadline in the app.
/// (Critic reconciliation #9 — no other file may define timeout constants.)
public enum TimeoutPolicy {
    /// One finish budget preserves the previous worst case on slow links
    /// (two seconds to flush the end plus six for the final reply).
    public static let liveFinal: TimeInterval = 8
    // A Gemini completion can overtake a final. Cover the
    // 250 ms regression trace with scheduling headroom inside liveFinal.
    static let geminiInputGrace: Duration = .milliseconds(350)

    /// TCP+TLS connect budget before the attempt is abandoned.
    public static let connect: TimeInterval = 5
    /// Time to the first SSE byte after the request body is sent.
    public static let timeToFirstByte: TimeInterval = 10
    /// Max gap between SSE chunks once streaming has begun.
    public static let interChunkStall: TimeInterval = 10
    /// When the HUD flips to the "Still working…" slow state.
    public static let slowStateUI: TimeInterval = 3

    /// Overall per-request deadline. Scales gently with audio length:
    /// 5s clip → 31s; 10min clip → 2.5min. Never the unbounded 2×duration formula.
    public static func overallDeadline(audioDuration: TimeInterval) -> TimeInterval {
        30 + audioDuration / 4
    }

    /// FluidAudio 0.18.5 AsrModels.load loads components in sequence (checked
    /// 2026-12-30). On an M1 Pro the first encoder compile alone took 63.5s.
    /// Allow a second minute for slower cold loads and the first decode.
    static func parakeetDeadline(audioDuration: TimeInterval, isReady: Bool) -> TimeInterval {
        let normal = overallDeadline(audioDuration: audioDuration)
        return isReady ? normal : max(normal, 120)
    }

    /// Backstop for `URLSessionConfiguration.timeoutIntervalForResource`: a
    /// whole-request ceiling URLSession enforces even if our own deadline race
    /// is somehow not running. It must stay ABOVE `overallDeadline` for every
    /// dictation the app will accept, or it would cut short a request the
    /// deadline still considers live — at F20's 10-minute recording cap
    /// `overallDeadline` is 180s, so this leaves a wide margin. It lives here
    /// because no other file may define a timeout constant (critic
    /// reconciliation #9); it used to sit inline in GeminiClient.
    public static let resourceCeiling: TimeInterval = 600

    struct DeadlineExceeded: Error {}

    /// Races an operation against a hard wall-clock deadline.
    ///
    /// Returns at the deadline even when the work ignores cancellation, as a
    /// Core ML load does: a task group would wait for it, and a 0.2 s deadline
    /// took as long as the load. The abandoned work's answer is dropped.
    static func withDeadline<T: Sendable>(
        seconds: TimeInterval,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let first = BoundedResult<Result<T, any Error>>()
        let work = Task {
            do { await first.resolve(.success(try await operation())) } catch { await first.resolve(.failure(error)) }
        }
        let timer = Task {
            try? await Task.sleep(for: .seconds(max(0, seconds)))
            await first.resolve(.failure(DeadlineExceeded()))
        }
        defer {
            work.cancel()
            timer.cancel()
        }
        return try await withTaskCancellationHandler {
            try await first.wait().get()
        } onCancel: {
            work.cancel()
            Task { await first.resolve(.failure(CancellationError())) }
        }
    }
}

extension ContinuousClock.Instant {
    var elapsedMilliseconds: Int {
        let elapsed = ContinuousClock.now - self
        return Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }
}
