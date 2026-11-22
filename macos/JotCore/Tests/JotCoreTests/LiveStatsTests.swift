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

import XCTest
@testable import JotCore

/// The counters that make live mode's reliability answerable, and the guard that
/// stops a broken live path taxing every dictation.
final class LiveStatsTests: XCTestCase {

    private var defaults: UserDefaults!
    private var stats: LiveStats!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "live-stats-tests-\(UUID().uuidString)")
        stats = LiveStats(defaults: defaults)
    }

    func testSuccessAndFallbackBothCountAsAttempts() {
        stats.recordSuccess()
        stats.recordFallback(.noFinal)
        stats.recordSuccess()
        XCTAssertEqual(stats.attempts, 3)
        XCTAssertEqual(stats.successes, 2)
        XCTAssertEqual(stats.count(of: .noFinal), 1)
    }

    /// The guard: three failures in a row stops it, because by then every
    /// dictation is paying for a handshake and then uploading anyway.
    func testStopsTryingAfterThreeConsecutiveFailures() {
        XCTAssertFalse(stats.shouldStopTrying)
        stats.recordFallback(.neverOpened)
        stats.recordFallback(.neverOpened)
        XCTAssertFalse(stats.shouldStopTrying, "two is a bad moment, not a broken feature")
        stats.recordFallback(.neverOpened)
        XCTAssertTrue(stats.shouldStopTrying)
    }

    /// A flaky network must heal itself — one good dictation is enough.
    func testOneSuccessClearsTheStreak() {
        for _ in 0..<5 { stats.recordFallback(.droppedMidSession) }
        XCTAssertTrue(stats.shouldStopTrying)
        stats.recordSuccess()
        XCTAssertFalse(stats.shouldStopTrying, "live must recover without the user touching a setting")
        XCTAssertEqual(stats.consecutiveFailures, 0)
    }

    // MARK: - The breaker heals

    final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    private func clockedStats() -> (LiveStats, Clock) {
        let clock = Clock()
        return (LiveStats(defaults: defaults, now: { clock.now }), clock)
    }

    /// The bug: success was the only way out, and a success needs a socket the
    /// tripped breaker would never open — so live stayed off on that Mac for
    /// good. After the cooldown, one dictation must be allowed to probe.
    func testTrippedBreakerAllowsAProbeAfterTheCooldown() {
        let (stats, clock) = clockedStats()
        for _ in 0..<LiveStats.failureLimit { stats.recordFallback(.neverOpened) }
        XCTAssertTrue(stats.shouldStopTrying)

        clock.now += LiveStats.cooldown - 1
        XCTAssertTrue(stats.shouldStopTrying, "still inside the pause")

        clock.now += 2
        XCTAssertFalse(stats.shouldStopTrying, "the pause must end on its own")
    }

    func testSuccessfulProbeClearsTheBreaker() {
        let (stats, clock) = clockedStats()
        for _ in 0..<LiveStats.failureLimit { stats.recordFallback(.droppedMidSession) }
        clock.now += LiveStats.cooldown + 1
        stats.recordSuccess()
        XCTAssertEqual(stats.consecutiveFailures, 0)
        XCTAssertFalse(stats.shouldStopTrying)
        XCTAssertNil(stats.pausedUntil)
    }

    /// A probe that fails starts the pause again from now, rather than leaving
    /// every following dictation to pay for another failed handshake.
    func testFailedProbeRearmsTheCooldown() {
        let (stats, clock) = clockedStats()
        for _ in 0..<LiveStats.failureLimit { stats.recordFallback(.neverOpened) }
        clock.now += LiveStats.cooldown + 1
        XCTAssertFalse(stats.shouldStopTrying)

        stats.recordFallback(.neverOpened)
        XCTAssertTrue(stats.shouldStopTrying, "a failed probe pauses live again")
        XCTAssertEqual(stats.pausedUntil, clock.now.addingTimeInterval(LiveStats.cooldown))
    }

    /// The pause survives a relaunch (it is in defaults) but cannot outlive its
    /// cooldown — including a streak written before the trip time existed.
    func testLegacyStreakWithoutATripTimeIsAllowedToProbe() {
        defaults.set(5, forKey: "liveConsecutiveFailures")
        let (stats, _) = clockedStats()
        XCTAssertFalse(stats.shouldStopTrying, "an old latched streak must not keep live off forever")
    }

    func testClockMovingBackwardsDoesNotExtendThePause() {
        let (stats, clock) = clockedStats()
        for _ in 0..<LiveStats.failureLimit { stats.recordFallback(.neverOpened) }
        clock.now -= 24 * 60 * 60
        XCTAssertFalse(stats.shouldStopTrying)
    }

    func testPauseNoticeOnlyWhilePaused() throws {
        let (stats, clock) = clockedStats()
        XCTAssertNil(stats.pauseNotice)
        for _ in 0..<LiveStats.failureLimit { stats.recordFallback(.neverOpened) }
        let notice = try XCTUnwrap(stats.pauseNotice)
        XCTAssertTrue(notice.contains("paused"), notice)
        XCTAssertTrue(notice.contains("30 minutes"), notice)
        clock.now += LiveStats.cooldown
        XCTAssertNil(stats.pauseNotice)
    }

    /// Re-enabling the toggle is an explicit "try again", but must not erase the
    /// evidence — the footer should still tell the truth afterwards.
    func testClearStreakKeepsHistory() {
        for _ in 0..<4 { stats.recordFallback(.truncated) }
        stats.clearStreak()
        XCTAssertFalse(stats.shouldStopTrying)
        XCTAssertEqual(stats.attempts, 4, "history survives")
        XCTAssertEqual(stats.count(of: .truncated), 4)
    }

    func testNoSummaryBeforeAnyAttempts() {
        XCTAssertNil(stats.summary, "an empty stat line is worse than none")
    }

    func testSummaryReportsRateAndDominantReason() throws {
        for _ in 0..<7 { stats.recordSuccess() }
        for _ in 0..<3 { stats.recordFallback(.droppedMidSession) }
        let summary = try XCTUnwrap(stats.summary)
        XCTAssertTrue(summary.contains("7 of the last 10"), summary)
        XCTAssertTrue(summary.contains("70%"), summary)
        XCTAssertTrue(summary.contains("dropped mid-sentence"),
                      "the dominant reason is what tells the user whether to blame wifi or us: \(summary)")
    }

    func testPerfectRunMentionsNoFailure() throws {
        for _ in 0..<4 { stats.recordSuccess() }
        let summary = try XCTUnwrap(stats.summary)
        XCTAssertFalse(summary.contains("fell back"), summary)
    }

    /// The session's own free-text reasons must land in the right bucket, or the
    /// footer will confidently blame the wrong thing.
    func testClassificationOfRealSessionReasons() {
        XCTAssertEqual(LiveStats.classify("dropped 3 chunks — stream is truncated", setupCompleted: true), .truncated)
        XCTAssertEqual(LiveStats.classify("setup never completed", setupCompleted: false), .neverOpened)
        XCTAssertEqual(LiveStats.classify("connect failed: offline", setupCompleted: false), .neverOpened)
        XCTAssertEqual(LiveStats.classify("no final transcript before deadline: turn never completed",
                                          setupCompleted: true), .noFinal)
        XCTAssertEqual(LiveStats.classify("final transcript was empty", setupCompleted: true), .noFinal)
        XCTAssertEqual(LiveStats.classify("server sent goAway", setupCompleted: true), .droppedMidSession)
        XCTAssertEqual(LiveStats.classify("something nobody anticipated", setupCompleted: true), .droppedMidSession,
                       "an unknown reason must still be counted, not dropped")
    }

    /// System error text says "connection" and "connected" about sockets that
    /// opened fine and then died. Those dropped mid-sentence; they did not fail
    /// to open, and the footer must not tell the user they did.
    func testConnectionLostAfterSetupIsADropNotANeverOpened() {
        XCTAssertEqual(LiveStats.classify("receive failed: The network connection was lost.", setupCompleted: true),
                       .droppedMidSession)
        XCTAssertEqual(LiveStats.classify("send failed: Socket is not connected", setupCompleted: true),
                       .droppedMidSession)
        XCTAssertEqual(LiveStats.classify("activityEnd failed: connection reset", setupCompleted: true),
                       .droppedMidSession)
    }

    /// And before setup, every reason is "never opened", whatever the text says.
    func testAnythingBeforeSetupIsNeverOpened() {
        XCTAssertEqual(LiveStats.classify("no final transcript", setupCompleted: false), .neverOpened)
        XCTAssertEqual(LiveStats.classify("dropped 2 chunks — stream is truncated", setupCompleted: false),
                       .neverOpened)
    }

    func testResetClearsEverything() {
        stats.recordSuccess()
        stats.recordFallback(.noFinal)
        stats.reset()
        XCTAssertEqual(stats.attempts, 0)
        XCTAssertEqual(stats.successes, 0)
        XCTAssertEqual(stats.count(of: .noFinal), 0)
        XCTAssertNil(stats.summary)
    }

    func testPerProviderBreakersAreIsolatedAndLocalUsesLocalCopy() throws {
        let gemini = LiveStats(provider: .gemini, defaults: defaults)
        let parakeet = LiveStats(provider: .parakeet, defaults: defaults)
        for _ in 0..<LiveStats.failureLimit { gemini.recordFallback(.neverOpened) }
        XCTAssertTrue(gemini.shouldStopTrying)
        XCTAssertFalse(parakeet.shouldStopTrying, "Gemini failures must not pause Parakeet live")

        for _ in 0..<LiveStats.failureLimit { parakeet.recordFallback(.neverOpened) }
        let summary = try XCTUnwrap(parakeet.summary)
        XCTAssertTrue(summary.contains("local stream could not start"), summary)
        let notice = try XCTUnwrap(parakeet.pauseNotice)
        XCTAssertTrue(notice.contains("transcribe from the clip"), notice)
    }
}
