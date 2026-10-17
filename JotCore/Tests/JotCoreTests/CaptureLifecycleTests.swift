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

/// The decisions `AudioCaptureEngine` makes at the two moments it used to lose
/// words: key-up (which buffer is the tail?) and a configuration change racing
/// stop (may this rebuild open a new engine?). AVAudioEngine cannot run in CI,
/// so the decisions are pure and tested here; the engine only executes them.
final class CaptureLifecycleTests: XCTestCase {

    // MARK: - Tail drain

    /// The bug: three buffers were queued behind the converter at key-up, and
    /// the first of them to land woke stop(), which then tore down the engine
    /// while the HAL was still filling the real tail.
    func testQueuedBuffersDoNotSatisfyTheTailWait() {
        var tail = TailDrainTracker()
        let queued = (1...3).map { _ in tail.deliver() }
        let mark = tail.mark
        XCTAssertTrue(tail.park(after: mark))
        for stamp in queued {
            XCTAssertFalse(tail.land(stamp), "buffer \(stamp) was already handed over at key-up — it is not the tail")
        }
        let inFlight = tail.deliver()
        XCTAssertTrue(tail.land(inFlight), "the buffer delivered after key-up is the tail")
    }

    /// The in-flight buffer can land between stop() taking its mark and parking.
    /// Parking must then refuse, or stop() would sit out the whole cap for a
    /// buffer that is already on disk.
    func testTailThatAlreadyLandedDoesNotPark() {
        var tail = TailDrainTracker()
        _ = tail.deliver()
        let mark = tail.mark
        let inFlight = tail.deliver()
        XCTAssertFalse(tail.land(inFlight), "nobody is waiting yet")
        XCTAssertFalse(tail.park(after: mark), "it already landed — there is nothing to wait for")
        XCTAssertNil(tail.waitingAfter)
    }

    /// A failed conversion or write still "lands": the tail arrived, there is
    /// simply nothing more worth waiting for. The tracker cannot tell the two
    /// apart, which is the point — the engine calls land() on every exit path.
    func testWakesExactlyOnce() {
        var tail = TailDrainTracker()
        XCTAssertTrue(tail.park(after: tail.mark))
        let first = tail.deliver()
        let second = tail.deliver()
        XCTAssertTrue(tail.land(first))
        XCTAssertFalse(tail.land(second), "a continuation resumed twice is a crash")
    }

    /// The cap expired: a buffer landing afterwards must not reach for a waiter
    /// that has already been resumed.
    func testUnparkedWaitIsNeverWoken() {
        var tail = TailDrainTracker()
        XCTAssertTrue(tail.park(after: tail.mark))
        tail.unpark()
        XCTAssertFalse(tail.land(tail.deliver()))
    }

    func testLandingWithNobodyWaitingIsHarmless() {
        var tail = TailDrainTracker()
        for _ in 0..<5 { XCTAssertFalse(tail.land(tail.deliver())) }
        XCTAssertEqual(tail.lastLanded, 5)
    }

    // MARK: - Configuration change

    private func decide(
        stopping: Bool = false,
        fromCurrentEngine: Bool = true,
        engineRunning: Bool = false,
        rebuildsSoFar: Int = 0,
        sessionDevice: UInt32? = 42,
        currentDefault: UInt32? = 42
    ) -> ConfigurationChangeResponse {
        ConfigurationChangeResponse.decide(
            stopping: stopping,
            fromCurrentEngine: fromCurrentEngine,
            engineRunning: engineRunning,
            rebuildsSoFar: rebuildsSoFar,
            maxRebuilds: 5,
            sessionDevice: sessionDevice,
            currentDefault: currentDefault
        )
    }

    /// The P1: a rebuild queued just before stop() opened a new engine after the
    /// session ended (mic indicator stuck on). `stopping` is raised before stop()
    /// awaits anything, so it must veto every rebuild — even one that would
    /// otherwise trip the breaker and report a dead engine for a finished session.
    func testStoppingVetoesEveryRebuild() {
        XCTAssertEqual(decide(stopping: true), .ignore)
        XCTAssertEqual(decide(stopping: true, currentDefault: 7), .ignore)
        XCTAssertEqual(decide(stopping: true, rebuildsSoFar: 99), .ignore)
    }

    /// A notice from an engine already replaced (posted before its observer was
    /// removed, delivered after) must not tear down the healthy replacement.
    func testNoticeFromAReplacedEngineIsIgnored() {
        XCTAssertEqual(decide(fromCurrentEngine: false), .ignore)
    }

    func testRunningEngineHasNothingToRebuild() {
        XCTAssertEqual(decide(engineRunning: true), .ignore)
    }

    func testSameDeviceRebuilds() {
        XCTAssertEqual(decide(), .rebuild(deviceChanged: false))
    }

    func testDeviceSwitchRebuildsOnTheNewDefault() {
        XCTAssertEqual(decide(currentDefault: 7), .rebuild(deviceChanged: true))
        XCTAssertEqual(decide(currentDefault: nil), .rebuild(deviceChanged: true))
    }

    /// Five rebuilds are allowed; the sixth notice gives up.
    func testCircuitBreakerTripsAfterTheLimit() {
        XCTAssertEqual(decide(rebuildsSoFar: 4), .rebuild(deviceChanged: false))
        XCTAssertEqual(decide(rebuildsSoFar: 5), .giveUp)
    }

    // MARK: - Callbacks

    /// The coordinator reassigns `onLevel` on main while the tap thread reads it
    /// ~10 times a second. Unsynchronized, that is a retain/release race on the
    /// closure — rare, and a crash when it lands. Smoke test only: it cannot
    /// prove the absence of a race, but it hammers exactly that pattern
    /// (constructing the engine touches no audio hardware), and without the lock
    /// it reports data races under `./scripts/test.sh --sanitize=thread`.
    func testCallbacksSurviveConcurrentReassignment() {
        let engine = AudioCaptureEngine()
        let calls = ManagedAtomicCounter()
        DispatchQueue.concurrentPerform(iterations: 2_000) { index in
            if index.isMultiple(of: 2) {
                engine.onLevel = { _ in calls.increment() }
                engine.onEngineDied = { _ in calls.increment() }
            } else {
                engine.onLevel?(0.5)
                engine.onEngineDied?("test")
            }
        }
        engine.onLevel?(0.5)
        XCTAssertGreaterThan(calls.value, 0)
    }
}

/// Just enough of a counter for the smoke test above.
private final class ManagedAtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

/// F21 "Mic didn't start": a graph prepared at one hardware rate, started after
/// the device moved to another, runs with a tap that never fires.
final class WarmGraphCheckTests: XCTestCase {
    func testSameDeviceSameRateIsReusable() {
        XCTAssertTrue(WarmGraphCheck.isReusable(
            prewarmedDevice: 78, sessionDevice: 78, builtSampleRate: 48_000, currentSampleRate: 48_000))
    }

    // The field failure: built-in mic prewarmed at 24 kHz during an AirPods
    // session, flipped to 48 kHz when the AirPods let go of the route.
    func testRateFlipUnderAnIdleGraphMakesItStale() {
        XCTAssertFalse(WarmGraphCheck.isReusable(
            prewarmedDevice: 78, sessionDevice: 78, builtSampleRate: 24_000, currentSampleRate: 48_000))
    }

    func testDeviceMoveMakesItStale() {
        XCTAssertFalse(WarmGraphCheck.isReusable(
            prewarmedDevice: 78, sessionDevice: 104, builtSampleRate: 48_000, currentSampleRate: 48_000))
    }

    func testUnknownRateFallsBackToTheWatchdog() {
        XCTAssertTrue(WarmGraphCheck.isReusable(
            prewarmedDevice: 78, sessionDevice: 78, builtSampleRate: 48_000, currentSampleRate: nil))
    }
}

final class FirstBufferWatchdogTests: XCTestCase {
    func testDeadlinesFollowTheTransport() {
        XCTAssertEqual(FirstBufferWatchdog.deadline(forTransport: "built-in"), 0.6)
        XCTAssertEqual(FirstBufferWatchdog.deadline(forTransport: "bluetooth"), 2.0)
        XCTAssertEqual(FirstBufferWatchdog.deadline(forTransport: "unknown"), 1.0)
        // Bluetooth must outlast an HFP switch (~1.5 s) or it restarts a mic that
        // was about to work.
        XCTAssertGreaterThan(FirstBufferWatchdog.deadline(forTransport: "bluetooth-le"), 1.5)
    }

    func testABufferSinceThisStartIsFine() {
        XCTAssertEqual(decide(armed: 3, current: 3, delivered: 3), .fine)
    }

    func testNoBufferSinceThisStartRestarts() {
        // Delivered under generation 2 (the previous engine) — not this one.
        XCTAssertEqual(decide(armed: 3, current: 3, delivered: 2), .restart)
    }

    func testANewerStartSupersedesTheCheck() {
        // A config-change rebuild started generation 4; its own watchdog decides.
        XCTAssertEqual(decide(armed: 3, current: 4, delivered: 0), .fine)
    }

    func testStoppingNeverRestarts() {
        XCTAssertEqual(decide(armed: 3, current: 3, delivered: 0, stopping: true), .fine)
    }

    func testGivesUpAfterTheRestartBudget() {
        XCTAssertEqual(decide(armed: 3, current: 3, delivered: 0, restarts: FirstBufferWatchdog.maxRestarts - 1), .restart)
        XCTAssertEqual(decide(armed: 3, current: 3, delivered: 0, restarts: FirstBufferWatchdog.maxRestarts), .giveUp)
    }

    private func decide(
        armed: UInt64, current: UInt64, delivered: UInt64, stopping: Bool = false, restarts: Int = 0
    ) -> FirstBufferWatchdog.Decision {
        FirstBufferWatchdog.decide(
            stopping: stopping,
            armedGeneration: armed,
            currentGeneration: current,
            deliveredGeneration: delivered,
            restartsSoFar: restarts
        )
    }
}
