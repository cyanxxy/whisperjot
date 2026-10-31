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

/// Local, on-device counters for how often live transcription actually works.
///
/// Live mode cannot lose words — a bad session falls back to uploading the
/// recording. What that safety costs is *visibility*: every failure looks like a
/// slightly slower dictation, so a live path that is broken for a whole week is
/// indistinguishable from one that is merely sometimes slow. Nobody would notice,
/// and nobody could answer "is live mode good?" with a number.
///
/// This is that number. It stays on this Mac — `UserDefaults`, no network, no
/// identifiers, nothing that leaves the device. The repository's no-telemetry
/// rule is about not phoning home, not about refusing to count for the user's own
/// benefit, and the Settings footer that reads these counters is the whole point:
/// the person deciding whether to leave live mode on gets the evidence.
public struct LiveStats: Sendable {

    /// Why a dictation did not use its live transcript. Kept coarse on purpose:
    /// these are for a human reading one line of Settings, not an analytics
    /// schema, and a long tail of near-identical reasons would obscure the
    /// distinction that matters — network, or us.
    public enum Fallback: String, Sendable, CaseIterable {
        /// The socket never opened: offline, refused, or the handshake timed out.
        case neverOpened
        /// It opened, then died, or the server ended it.
        case droppedMidSession
        /// Audio was evicted from the ring, so the transcript would be truncated.
        case truncated
        /// The server never sent a final transcript in time.
        case noFinal
    }

    private static let attemptsKey = "liveAttempts"
    private static let successesKey = "liveSuccesses"
    private static let reasonPrefix = "liveFallback_"
    private static let consecutiveKey = "liveConsecutiveFailures"
    private static let trippedAtKey = "liveBreakerTrippedAt"

    /// `UserDefaults` is thread-safe but Foundation does not mark it
    /// `Sendable`, and the injection seam the tests use needs the instance
    /// itself, not a suite name. The unsafety is Foundation's annotation gap,
    /// not this type's: every access below is a `defaults.set`/`integer(forKey:)`.
    nonisolated(unsafe) private let defaults: UserDefaults
    private let now: @Sendable () -> Date

    public init(defaults: UserDefaults = .standard, now: @escaping @Sendable () -> Date = { Date() }) {
        self.defaults = defaults
        self.now = now
    }

    public func recordSuccess() {
        defaults.set(defaults.integer(forKey: Self.attemptsKey) + 1, forKey: Self.attemptsKey)
        defaults.set(defaults.integer(forKey: Self.successesKey) + 1, forKey: Self.successesKey)
        defaults.set(0, forKey: Self.consecutiveKey)
        defaults.removeObject(forKey: Self.trippedAtKey)
    }

    public func recordFallback(_ reason: Fallback) {
        defaults.set(defaults.integer(forKey: Self.attemptsKey) + 1, forKey: Self.attemptsKey)
        let key = Self.reasonPrefix + reason.rawValue
        defaults.set(defaults.integer(forKey: key) + 1, forKey: key)
        let streak = defaults.integer(forKey: Self.consecutiveKey) + 1
        defaults.set(streak, forKey: Self.consecutiveKey)
        // Tripping, or a probe after the cooldown failing: either way the pause
        // starts again from now.
        if streak >= Self.failureLimit {
            defaults.set(now().timeIntervalSince1970, forKey: Self.trippedAtKey)
        }
    }

    public var attempts: Int { defaults.integer(forKey: Self.attemptsKey) }
    public var successes: Int { defaults.integer(forKey: Self.successesKey) }
    public var consecutiveFailures: Int { defaults.integer(forKey: Self.consecutiveKey) }

    public func count(of reason: Fallback) -> Int {
        defaults.integer(forKey: Self.reasonPrefix + reason.rawValue)
    }

    /// Pause live after this many failures in a row.
    ///
    /// Every failed attempt costs a handshake and then the full upload anyway, so
    /// a live path that is reliably broken makes every dictation slower than
    /// having the feature off. Three is enough to distinguish a bad afternoon
    /// from a bad build.
    public static let failureLimit = 3

    /// How long a tripped breaker stays tripped before one dictation is allowed
    /// to try live again.
    ///
    /// A pause, not a latch. The first version stopped opening sockets for
    /// good: the only thing that cleared the streak was a success, and a success
    /// needs a socket — so one bad hotel wifi switched live off on that Mac
    /// forever, across relaunches, while promising it would heal itself. Now,
    /// once this has passed, the next dictation is a probe: if it works the
    /// streak clears, and if it fails the pause starts again.
    public static let cooldown: TimeInterval = 30 * 60

    /// When live will next be tried, while the breaker is tripped; nil when
    /// live should be attempted.
    public var pausedUntil: Date? {
        guard consecutiveFailures >= Self.failureLimit,
              let stamp = defaults.object(forKey: Self.trippedAtKey) as? Double
        else {
            // A streak with no trip time was written before the pause existed.
            // Let it probe rather than stay off with no way back.
            return nil
        }
        let trippedAt = Date(timeIntervalSince1970: stamp)
        let elapsed = now().timeIntervalSince(trippedAt)
        // A clock that moved backwards must not stretch the pause out of reach.
        guard elapsed >= 0, elapsed < Self.cooldown else { return nil }
        return trippedAt.addingTimeInterval(Self.cooldown)
    }

    public var shouldStopTrying: Bool { pausedUntil != nil }

    /// Clears the streak without clearing the history — used when the user turns
    /// live mode on again, which is an explicit "try once more".
    public func clearStreak() {
        defaults.set(0, forKey: Self.consecutiveKey)
        defaults.removeObject(forKey: Self.trippedAtKey)
    }

    public func reset() {
        defaults.removeObject(forKey: Self.attemptsKey)
        defaults.removeObject(forKey: Self.successesKey)
        defaults.removeObject(forKey: Self.consecutiveKey)
        defaults.removeObject(forKey: Self.trippedAtKey)
        for reason in Fallback.allCases {
            defaults.removeObject(forKey: Self.reasonPrefix + reason.rawValue)
        }
    }

    /// One honest line for the Settings footer.
    ///
    /// Names the dominant failure when there is one, because "live worked 40% of
    /// the time" is not actionable while "usually because the connection dropped"
    /// tells the user whether to blame their wifi or the feature.
    public var summary: String? {
        guard attempts > 0 else { return nil }
        let percent = Int((Double(successes) / Double(attempts) * 100).rounded())
        var line = "Used live for \(successes) of the last \(attempts) dictations (\(percent)%)."
        let worst = Fallback.allCases
            .map { ($0, count(of: $0)) }
            .filter { $0.1 > 0 }
            .max { $0.1 < $1.1 }
        if let worst, successes < attempts {
            line += " Most fell back because \(Self.phrase(for: worst.0))."
        }
        return line
    }

    /// Says so when the breaker has paused live — otherwise the toggle reads
    /// "on" while every dictation quietly uploads, which is the invisible
    /// failure these counters exist to end.
    public var pauseNotice: String? {
        guard let until = pausedUntil else { return nil }
        let minutes = max(1, Int((until.timeIntervalSince(now()) / 60).rounded(.up)))
        let when = minutes == 1 ? "a minute" : "\(minutes) minutes"
        return "Live is paused after \(consecutiveFailures) failures in a row — dictations upload as usual. "
            + "It will try again in about \(when), or now if you switch it off and on."
    }

    static func phrase(for reason: Fallback) -> String {
        switch reason {
        case .neverOpened: return "the connection could not be opened"
        case .droppedMidSession: return "the connection dropped mid-sentence"
        case .truncated: return "audio arrived faster than it could be sent"
        case .noFinal: return "the transcript did not arrive in time"
        }
    }

    /// Maps a session's own explanation onto a coarse reason. The session's
    /// strings are for the log; these four are for the human.
    ///
    /// "Never opened" is decided by whether setup completed, not by reading the
    /// string. The strings carry system error text, and matching "connect" in
    /// them filed "The network connection was lost" and "Socket is not
    /// connected" — a connection that opened and then died — as one that never
    /// opened, which tells the user the opposite of what happened.
    public static func classify(_ why: String, setupCompleted: Bool) -> Fallback {
        guard setupCompleted else { return .neverOpened }
        let lowered = why.lowercased()
        if lowered.contains("truncated") { return .truncated }
        if lowered.contains("no final") || lowered.contains("transcript was empty") { return .noFinal }
        return .droppedMidSession
    }
}
