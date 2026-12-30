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

import XCTest
@testable import JotCore

private actor Destinations {
    private(set) var requests: [SettingsStore.TranscriptionProvider] = []

    func record(_ provider: SettingsStore.TranscriptionProvider) {
        requests.append(provider)
    }

    struct Endpoint: TranscriptionServicing {
        let provider: SettingsStore.TranscriptionProvider
        let log: Destinations

        func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
            await log.record(provider)
            return TranscriptionResult(rawTranscript: "words", cleanedTranscript: "Words.", modelID: provider.rawValue)
        }
    }
}

@MainActor
final class DestinationVerificationTests: RetryFixture {
    // Each run starts with exactly one eligible row, including legacy metadata
    // and a provider written by a newer build. Observe the actual service boundary.
    func testEveryAutomaticDestination() async throws {
        let providers = SettingsStore.TranscriptionProvider.allCases
        let origins: [String?] = providers.map(\.rawValue) + [nil, "unknown"]
        XCTAssertEqual(Set(providers.map(\.rawValue)).count, providers.count)
        for selected in providers {
            for origin in origins {
                for status in [SessionMeta.Status.queuedForRetry, .transcribing] {
                    let folder = try makeRow(status)
                    var saved = meta(folder)
                    saved.provider = origin
                    XCTAssertTrue(saved.write(to: folder))
                    store.upsert(meta: saved, folder: folder)
                    let log = Destinations()
                    let service = RoutingTranscriptionService(
                        gemini: Destinations.Endpoint(provider: .gemini, log: log),
                        others: Dictionary(uniqueKeysWithValues: providers.filter { $0 != .gemini }.map {
                            ($0, Destinations.Endpoint(provider: $0, log: log))
                        })
                    )
                    if status == .transcribing {
                        await RecoveryScanner(
                            store: store, transcription: service, audioRetentionDays: { 7 },
                            currentProvider: { selected }
                        ).scanAndRecover()
                    } else {
                        await RetryQueue(
                            store: store, transcription: service, isOnline: { true },
                            audioRetentionDays: { 7 }, currentProvider: { selected }
                        ).drain()
                    }
                    // There is no installed TinyASR pair in this temporary
                    // root. Even a matching row must wait for its pack.
                    let allowed = selected != .tinyASR && (origin == nil || origin == selected.rawValue)
                    let trace = "\(status) for \(origin ?? "legacy") → \(selected)"
                    let requests = await log.requests
                    XCTAssertEqual(requests, allowed ? [selected] : [], trace)
                    XCTAssertEqual(meta(folder).status, allowed ? .recovered : .queuedForRetry, trace)
                    XCTAssertEqual(meta(folder).provider, origin, trace)
                    XCTAssertTrue(store.delete(id: record(folder).id, removeFolder: true))
                }
            }
        }
    }
}

@MainActor
final class VerificationTests: XCTestCase {
    func testDictionarySubstitutesEachOriginalTokenOnce() {
        let tokens = ["a", "b", "aa", "a_b"]
        let choices = ["a", "b"].flatMap { wrong in
            ["a", "b"].map { ReplacementEngine.Rule(wrong: wrong, right: $0) }
        }
        for first in choices {
            for second in choices {
                let rules = [first, second]
                for code in 0..<256 {
                    let words = (0..<4).map { tokens[(code >> (2 * $0)) & 3] }
                    let input = words.joined(separator: " ")
                    let expected = words.map { word in
                        rules.first { $0.wrong == word }?.right ?? word
                    }.joined(separator: " ")
                    XCTAssertEqual(ReplacementEngine.apply(rules, to: input), expected, "\(rules), \(input)")
                }
            }
        }
    }

    func testCaptureHandoffForEveryStateTriple() {
        let states = SharedVectorSessionTests.states.map(\.0)
        let capturing: [DictationState] = [.warming, .recording(locked: false), .recording(locked: true)]
        for old in states {
            let menu = MenuBarStatus.derive(state: old, gap: nil, keyProblem: nil, keyName: "fn")
            XCTAssertEqual(menu.canStop, capturing.contains(old))
            XCTAssertEqual(menu.icon == .listening, capturing.contains(old))
            for pending in [false, true] {
                let keep = old == .recording(locked: true) || (old == .warming && pending)
                XCTAssertEqual(HotkeySessionSync.shouldResetGrammar(
                    afterRefusedBeginIn: old, handsFreePending: pending
                ), !keep)
            }
            for next in states {
                for live in states {
                    let end = HotkeySessionSync.shouldEndGrammarSession(from: old, to: next, live: live)
                    XCTAssertEqual(end, capturing.contains(old) && !capturing.contains(next) && !capturing.contains(live),
                                   "\(old) → \(next), now \(live)")
                }
            }
        }
    }

    // Enumerate all orders of delivery, landing, stop, waiter registration
    // and timeout. Only a buffer delivered AFTER stop can satisfy the waiter.
    func testAllTailDrainSchedules() {
        struct Schedule {
            var tail = TailDrainTracker()
            var delivered = 0
            var landed: Set<Int> = []
            var mark: Int?
            var registered = false
            var waiting = false
            var trace: [String] = []
        }
        func visit(_ s: Schedule) -> Int {
            XCTAssertEqual(s.tail.waitingAfter != nil, s.waiting, s.trace.description)
            var count = 0
            if s.delivered < 3 {
                var next = s
                next.delivered += 1
                next.trace.append("deliver \(next.delivered)")
                XCTAssertEqual(next.tail.deliver(), UInt64(next.delivered), next.trace.description)
                count += visit(next)
            }
            for stamp in 1..<(s.delivered + 1) where !s.landed.contains(stamp) {
                var next = s
                next.trace.append("land \(stamp)")
                next.landed.insert(stamp)
                let wake = s.waiting && stamp > (s.mark ?? s.delivered)
                XCTAssertEqual(next.tail.land(UInt64(stamp)), wake, next.trace.description)
                if wake { next.waiting = false }
                count += visit(next)
            }
            var next = s
            if let mark = s.mark {
                if !s.registered {
                    next.trace.append("park")
                    next.registered = true
                    next.waiting = !s.landed.contains { $0 > mark }
                    XCTAssertEqual(next.tail.park(after: UInt64(mark)), next.waiting, next.trace.description)
                    count += visit(next)
                } else if s.waiting {
                    next.trace.append("timeout")
                    next.waiting = false
                    next.tail.unpark()
                    count += visit(next)
                }
            } else {
                next.trace.append("stop")
                next.mark = s.delivered
                XCTAssertEqual(s.tail.mark, UInt64(s.delivered), next.trace.description)
                count += visit(next)
            }
            return max(count, 1)
        }
        XCTAssertEqual(visit(Schedule()), 876)
    }

    func testRingConservesBytesAndDrainsInOrder() {
        // All 5^5 action strings. The expected queue is the longest suffix
        // that fits, independent of how the ring accounts for evictions.
        let chunks = [2, 16_000, 32_000].enumerated().map { Data(repeating: UInt8($0.offset), count: $0.element) }
        for schedule in 0..<3125 {
            let ring = PCMRing(seconds: 1)
            var input = schedule
            var queue: [Data] = []
            var accepted = 0
            var dropped = 0
            for _ in 0..<5 {
                let action = input % 5
                input /= 5
                if action < 3 {
                    ring.append(chunks[action])
                    queue.append(chunks[action])
                    var remaining = 32_000
                    let kept = queue.reversed().prefix { chunk in
                        remaining -= chunk.count
                        return remaining >= 0
                    }
                    dropped += queue.count - kept.count
                    queue = Array(kept.reversed())
                } else {
                    let batch = ring.drain()
                    XCTAssertEqual(batch, queue, "schedule \(schedule)")
                    if action == 3 {
                        for chunk in batch { ring.markAccepted(chunk.count) }
                        accepted += queue.reduce(0) { $0 + $1.count }
                    }
                    // Action 4 represents a send that failed before accepting anything.
                    queue = []
                }
                XCTAssertEqual(ring.acceptedBytes, Int64(accepted), "schedule \(schedule)")
                XCTAssertEqual(ring.droppedChunks, dropped, "schedule \(schedule)")
                XCTAssertEqual(ring.didDrop, dropped > 0, "schedule \(schedule)")
            }
            XCTAssertEqual(ring.drain(), queue, "schedule \(schedule)")
        }
    }

    func testLiveTranscriptRequiresTheEntireRecording() throws {
        let suite = "verification-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let stats = LiveStats(defaults: defaults)
        for frames: Int64 in [1, 2, 16_000, 9_600_000] {
            for delta: Int64 in -2...2 {
                for text in ["", "words"] {
                    let recorder = LiveOutcomeRecorder(stats: stats)
                    let before = stats.attempts
                    let result = recorder.finalize(
                        text: text, acceptedBytes: frames * 2 + delta, framesWritten: frames,
                        modelID: "stub", source: "verification", replacementRules: { [] }
                    )
                    XCTAssertEqual(result?.rawTranscript, delta == 0 && !text.isEmpty ? text : nil)
                    recorder.record { _ in XCTFail("duplicate verdict") }
                    XCTAssertEqual(stats.attempts, before + 1)
                }
            }
        }
    }

    func testSecureInputAtEachInsertionCheckpoint() async {
        let results: [AXInserter.Result] = [.landed, .secureField, .focusElsewhere, .focusUnknown, .notPossible]
        for result in results {
            for mask in 0..<32 {
                let secureAtStart = mask & 1 != 0
                let secureAfterAX = mask & 2 != 0
                let canPost = mask & 4 != 0
                let allowSubmit = mask & 8 != 0
                let sameApp = mask & 16 != 0
                let board = FakePasteboard()
                var attempts = 0
                var pastes = 0
                var returns = 0
                let context = DictationContext(targetPID: 1)
                let paster = PasteInserter(pasteboard: board, restoreDelay: 1, waitsForRead: { true }) {
                    pastes += 1
                    board.appReadsText()
                    return true
                }
                let coordinator = InsertionCoordinator(
                    paster: paster, axInsert: { _, _ in attempts += 1; return result },
                    isSecureInputActive: { attempts == 0 ? secureAtStart : secureAfterAX },
                    frontmostApp: { sameApp ? context : DictationContext(targetPID: 2) },
                    canPostKeystrokes: { canPost }, submits: { true }, submitDelay: .zero,
                    postReturn: { returns += 1; return true }
                )
                let outcome = await coordinator.insert("words", context: context, allowSubmit: allowSubmit)
                let trace = "AX \(result), mask \(mask)"
                let blocked = secureAtStart || result == .secureField || (result != .landed && secureAfterAX)
                let pasted = !blocked && result != .landed && canPost
                let submit = !blocked && !secureAfterAX && sameApp && allowSubmit && result != .focusElsewhere
                    && (result == .landed || pasted)
                XCTAssertEqual(attempts, secureAtStart ? 0 : 1, trace)
                XCTAssertEqual(outcome, blocked ? .blockedSecureField :
                    (result == .landed || pasted ? .inserted : .fellBackToClipboard), trace)
                XCTAssertEqual(pastes, pasted ? 1 : 0, trace)
                XCTAssertEqual(returns, submit ? 1 : 0, trace)
                if blocked || result == .landed { XCTAssertEqual(board.changeCount, 0, trace) }
                paster.restoreNow()
            }
        }
    }
}
