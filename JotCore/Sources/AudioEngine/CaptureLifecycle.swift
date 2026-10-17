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

import CoreAudio
import Foundation

/// Which buffer `stop()` is actually waiting for.
///
/// The tap stamps every buffer as it hands it over; the write queue reports each
/// stamp as it lands. stop() marks the newest stamp it has seen and waits for a
/// buffer stamped AFTER it — the one the HAL was still filling at key-up. The old
/// rule woke on ANY landing, so a buffer that was merely queued behind the
/// converter satisfied the wait and the real tail was torn down unheard.
///
/// Pure and lock-free by itself: `AudioCaptureEngine` keeps it under `stateLock`,
/// which is what lets the decision be tested without a microphone.
struct TailDrainTracker: Equatable {
    private(set) var lastDelivered: UInt64 = 0
    private(set) var lastLanded: UInt64 = 0
    /// The mark a parked stop() is waiting past; nil when nobody waits.
    private(set) var waitingAfter: UInt64?

    /// Tap thread: stamp a buffer as the tap hands it over.
    mutating func deliver() -> UInt64 {
        lastDelivered += 1
        return lastDelivered
    }

    /// stop(): everything at or below this stamp was already handed over, so
    /// none of it is the in-flight buffer.
    var mark: UInt64 { lastDelivered }

    /// stop(): park a wait for the first buffer stamped after `mark`. False when
    /// it has already landed (it raced stop() here) — there is nothing to wait for.
    mutating func park(after mark: UInt64) -> Bool {
        guard lastLanded <= mark else { return false }
        waitingAfter = mark
        return true
    }

    /// Write queue: a buffer finished, written or not. True exactly once — when
    /// this is the landing a parked stop() was waiting for.
    mutating func land(_ stamp: UInt64) -> Bool {
        lastLanded = max(lastLanded, stamp)
        guard let waitingAfter, lastLanded > waitingAfter else { return false }
        self.waitingAfter = nil
        return true
    }

    /// The cap expired or the engine went away: stop waiting.
    mutating func unpark() {
        waitingAfter = nil
    }
}

/// What a configuration-change notification should do, decided on the write
/// queue from state read there — never on the notification's posting thread.
enum ConfigurationChangeResponse: Equatable {
    /// The session is stopping, the notice came from an engine already replaced,
    /// or the engine is in fact still running (spurious/self-induced notice).
    case ignore
    /// The reconnect circuit breaker tripped: leave the engine down, keep the audio.
    case giveUp
    /// Build a fresh engine. `deviceChanged` says whether the default input moved.
    case rebuild(deviceChanged: Bool)

    static func decide(
        stopping: Bool,
        fromCurrentEngine: Bool,
        engineRunning: Bool,
        rebuildsSoFar: Int,
        maxRebuilds: Int,
        sessionDevice: AudioDeviceID?,
        currentDefault: AudioDeviceID?
    ) -> ConfigurationChangeResponse {
        // stop() raises `stopping` before it touches anything, so a rebuild that
        // reaches the queue after that must never open a new engine.
        guard !stopping, fromCurrentEngine, !engineRunning else { return .ignore }
        // A config-change storm must never eat a session (the M2 field bug:
        // rebuild → notification → rebuild, zero frames captured).
        guard rebuildsSoFar < maxRebuilds else { return .giveUp }
        return .rebuild(deviceChanged: currentDefault != sessionDevice)
    }
}
