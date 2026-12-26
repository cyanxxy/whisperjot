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

@preconcurrency import AVFoundation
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

/// Whether a graph prepared ahead of the key press can still be started.
///
/// The tap is installed at the hardware format the device had WHEN THE GRAPH WAS
/// BUILT. macOS changes that under an idle graph without telling it — the
/// built-in mic flips 24 kHz ↔ 48 kHz as AirPods take or release the Bluetooth
/// route — and a prepared engine started on the stale format reports success and
/// then never delivers a buffer: the field's "Mic didn't start" (F21).
enum WarmGraphCheck {
    static func isReusable(
        prewarmedDevice: AudioDeviceID?,
        sessionDevice: AudioDeviceID?,
        builtSampleRate: Double?,
        currentSampleRate: Double?
    ) -> Bool {
        guard prewarmedDevice == sessionDevice else { return false }
        // Unknown on either side: nothing to compare. The first-buffer watchdog
        // is what catches a stale graph that slips through here.
        guard let builtSampleRate, let currentSampleRate else { return true }
        return builtSampleRate == currentSampleRate
    }
}

/// F21's second line of defence: `engine.start()` returning is not audio
/// flowing. If no buffer arrives within a transport-aware deadline, the engine is
/// rebuilt in place (same CAF, same session) — whatever silenced it, a stale
/// format, a Bluetooth renegotiation, a HAL that never spun up.
public enum FirstBufferWatchdog {
    /// Measured first-buffer latency: ~150 ms built-in, ~210 ms on an AirPods
    /// route already in HFP. Switching INTO HFP takes up to ~1.5 s, so a Bluetooth
    /// deadline tighter than that would restart a mic that was about to work.
    static func deadline(forTransport transport: String) -> TimeInterval {
        switch transport {
        case "built-in", "usb", "thunderbolt", "display": return 0.6
        case "bluetooth", "bluetooth-le": return 2.0
        default: return 1.0
        }
    }

    /// Whether "listening" must wait for the first buffer. On a headset that
    /// takes up to the 1.5 s above, and the user spoke into it. Every other mic
    /// is cued at once: it opens within the cue itself, and a cue played later
    /// than it has to be is recorded through the speakers.
    public static func cueWaitsForAudio(transport: String = AudioInputDevices.transportDescription()) -> Bool {
        transport == "bluetooth" || transport == "bluetooth-le"
    }

    /// Restarts per session before giving up and ending the session, so the
    /// user isn't left talking into a dead mic until they let go of the key.
    static let maxRestarts = 2

    enum Decision: Equatable {
        /// Audio arrived, the session is stopping, or a newer start superseded this one.
        case fine
        case restart
        case giveUp
    }

    static func decide(
        stopping: Bool,
        armedGeneration: UInt64,
        currentGeneration: UInt64,
        deliveredGeneration: UInt64,
        restartsSoFar: Int
    ) -> Decision {
        guard !stopping, armedGeneration == currentGeneration else { return .fine }
        guard deliveredGeneration < armedGeneration else { return .fine }
        return restartsSoFar < maxRestarts ? .restart : .giveUp
    }
}

/// Notices a microphone that is "running" but replaying one buffer.
///
/// Seen on a Bluetooth headset on macOS 27 (2026-12-25): a 3.7 s dictation was
/// 37 copies of the same 100 ms. Buffers kept arriving, so `FirstBufferWatchdog`
/// was satisfied; the words were never recorded, and the model was asked to
/// transcribe the loop. A real microphone never produces the same non-silent
/// samples twice in a row, so one exact repeat is already proof. Digital silence
/// is exempt: a muted mic legitimately sends zeros forever.
struct StuckInputDetector {
    /// Copies in a row before the mic is restarted (~100 ms each).
    static let repeatsBeforeRestart = 2
    static let maxRestarts = 2

    enum Verdict: Equatable {
        case fresh
        /// A copy of the buffer before it: nothing new to record.
        case repeated
        case restart
        case giveUp
    }

    private var previous: AVAudioPCMBuffer?
    private var repeats = 0
    private var restarts = 0
    private var gaveUp = false

    mutating func observe(_ buffer: AVAudioPCMBuffer) -> Verdict {
        defer { previous = buffer }
        guard let previous, Self.holdsSameSound(previous, buffer) else {
            repeats = 0
            return .fresh
        }
        repeats += 1
        guard repeats >= Self.repeatsBeforeRestart, !gaveUp else { return .repeated }
        repeats = 0
        guard restarts < Self.maxRestarts else {
            gaveUp = true
            return .giveUp
        }
        restarts += 1
        return .restart
    }

    /// Byte-identical, and not digital silence.
    static func holdsSameSound(_ a: AVAudioPCMBuffer, _ b: AVAudioPCMBuffer) -> Bool {
        guard a.frameLength == b.frameLength, a.frameLength > 0, a.format == b.format else { return false }
        let left = UnsafeMutableAudioBufferListPointer(a.mutableAudioBufferList)
        let right = UnsafeMutableAudioBufferListPointer(b.mutableAudioBufferList)
        var heardSomething = false
        for (x, y) in zip(left, right) {
            let size = Int(min(x.mDataByteSize, y.mDataByteSize))
            guard let p = x.mData, let q = y.mData, memcmp(p, q, size) == 0 else { return false }
            let bytes = UnsafeRawBufferPointer(start: p, count: size)
            // Float silence may carry the sign bit. Compare sample values
            // only after the byte comparison found a repeated buffer.
            if a.format.commonFormat == .pcmFormatFloat32 {
                heardSomething = heardSomething || bytes.bindMemory(to: Float.self).contains { $0 != 0 }
            } else {
                heardSomething = heardSomething || bytes.contains { $0 != 0 }
            }
        }
        return heardSomething
    }
}
