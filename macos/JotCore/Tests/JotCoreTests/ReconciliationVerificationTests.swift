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

@preconcurrency import AVFoundation
import XCTest
@testable import JotCore

@MainActor
final class ReconciliationVerificationTests: RetryFixture {
    private actor Recorder: TranscriptionServicing {
        private let expected: Data
        private(set) var requests = [DictationContext]()
        init(_ file: URL) throws { expected = try Data(contentsOf: file) }

        func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
            XCTAssertEqual(try Data(contentsOf: audioURL), expected)
            requests.append(context)
            return TranscriptionResult(rawTranscript: "test", cleanedTranscript: "Test.", modelID: "stub")
        }
    }

    private let shapes: [(SessionMeta.Status, String?, String?)] = [
        (.queuedForRetry, "offline", nil),
        (.queuedForRetry, "recovered", nil),
        (.failed, "local_model", nil),
        (.failed, "timeout", nil),
        (.failed, "auth", nil),
        (.failed, "model", nil),
        (.failed, "bad_request", nil),
        (.inserted, nil, "original"),
        (.recovered, "partial", "part"),
        (.cancelled, nil, nil)
    ]

    // AVAudioFile.write(from:) reviewed 2026-12-26. Reuse a closed
    // synthetic CAF, with an ordinary session folder for each case.
    private func fixture() throws -> URL {
        let url = root.appendingPathComponent("source.caf")
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                                 channels: 1, interleaved: true))
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let samples = Speech.tone(hertz: 437, seconds: 12, rate: 16_000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = buffer.frameCapacity
        let channel = try XCTUnwrap(buffer.int16ChannelData)
        channel[0].update(from: samples, count: samples.count)
        try file.write(from: buffer)
        return url
    }

    private func seed(_ audio: URL, shape: (SessionMeta.Status, String?, String?), indexed: Bool, damage: Int) throws -> URL {
        let (status, code, words) = shape
        var item = SessionMeta(id: UUID(), startedAt: clock.addingTimeInterval(-172_800), status: status)
        item.rawTranscript = words
        item.cleanedTranscript = words
        item.errorCode = code
        item.audioDurationSeconds = 12
        item.provider = (code == "local_model" ? SettingsStore.TranscriptionProvider.parakeet : .openAI).rawValue
        let folder = try FileLayout.makeSessionFolder(id: item.id, now: item.startedAt)
        try FileManager.default.copyItem(at: audio, to: FileLayout.audioCAF(in: folder))
        XCTAssertTrue(item.write(to: folder))
        if indexed { store.upsert(meta: item, folder: folder) }
        let path = FileLayout.metaJSON(in: folder)
        if damage == 1 { try FileManager.default.removeItem(at: path) }
        if damage == 2 { try Data("{".utf8).write(to: path) }
        return folder
    }

    func testOneFolderCannotSpendMoreThanOneAutomaticBudget() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let source = try fixture()
        let service = ScriptedTranscription { _ in throw TranscriptionError.timeout }
        let queue = RetryQueue(store: store, transcription: service, isOnline: { true },
                               audioRetentionDays: { 0 }, currentProvider: { .openAI })
        var violations = [String]()
        for indexed in [false, true] {
            for damage in 0...2 {
                let folder = try seed(source, shape: (.queuedForRetry, "offline", nil), indexed: indexed, damage: damage)
                var perDrain = [Int]()
                for _ in 0..<7 {
                    store.reindex()
                    let before = service.callCount
                    await queue.drain(trigger: .networkRestored)
                    perDrain.append(service.callCount - before)
                }
                let final = try XCTUnwrap(SessionMeta.read(from: folder))
                XCTAssertEqual(final.retryAttempts ?? 0, perDrain.reduce(0, +))
                if damage == 0 {
                    XCTAssertEqual(perDrain, [1, 1, 1, 1, 1, 0, 0])
                    XCTAssertEqual(final.errorCode, "retry_exhausted")
                } else if !indexed {
                    XCTAssertEqual(perDrain, Array(repeating: 0, count: 7))
                }
                if perDrain.contains(where: { $0 > 1 }) || perDrain.reduce(0, +) > RetryQueue.maxAttempts {
                    violations.append("damage=\(damage), indexed=\(indexed), calls=\(perDrain)")
                }
                try clean(folder)
            }
        }
        XCTAssertTrue(violations.isEmpty, violations.joined(separator: " | "))
    }

    func testAlreadySelectedRetryRechecksTheFolderIdentity() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let history = try XCTUnwrap(store)
        let source = try fixture()
        let queue = RetryQueue(store: history, transcription: stub, isOnline: { true },
                               audioRetentionDays: { 0 }, currentProvider: { .gemini })
        var violations = [String]()
        for damage in 0...2 {
            for removeOldIndexEntry in [false, true] {
                let first = try makeRow(.queuedForRetry, code: "offline", age: 259_200)
                try FileManager.default.removeItem(at: FileLayout.audioCAF(in: first))
                try FileManager.default.copyItem(at: source, to: FileLayout.audioCAF(in: first))
                let second = try seed(source, shape: (.failed, "local_model", nil), indexed: true, damage: 0)
                let oldID = record(second).id
                let before = stub.callCount
                stub.answer(first) { _ in
                    if damage == 1 { try FileManager.default.removeItem(at: FileLayout.metaJSON(in: second)) }
                    if damage == 2 { try Data("{".utf8).write(to: FileLayout.metaJSON(in: second)) }
                    if removeOldIndexEntry { XCTAssertTrue(history.delete(id: oldID, removeFolder: false)) }
                    history.reindex()
                    return TranscriptionResult(rawTranscript: "first", cleanedTranscript: "First.", modelID: "test")
                }
                await queue.drain(trigger: .launch)
                XCTAssertEqual(SessionMeta.read(from: first)?.rawTranscript, "first")
                if stub.callCount - before != 1 {
                    violations.append("damage=\(damage), removed=\(removeOldIndexEntry)")
                }
                XCTAssertTrue(history.deleteAll(removeFolders: true))
            }
        }
        XCTAssertTrue(violations.isEmpty, "\(violations.count)/6 stale candidates: \(violations)")
    }

    private func clean(_ folder: URL) throws {
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        store.reindex()
        XCTAssertTrue(store.records().isEmpty)
    }

    func testSalvageDoesNotInheritAutomaticQueueMembership() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let audio = try fixture()
        let endpoint = try Recorder(audio)
        let other = try XCTUnwrap(stub)
        let router = RoutingTranscriptionService(gemini: endpoint, others: [.openAI: other, .parakeet: other])
        let scanner = RecoveryScanner(store: store, transcription: router, audioRetentionDays: { 0 }, currentProvider: { .gemini })
        let queue = RetryQueue(store: store, transcription: router, isOnline: { true },
                               audioRetentionDays: { 0 }, currentProvider: { .gemini })
        var total = 0, requests = 0, local = 0, repeated = 0
        var first = [String]()
        for shape in shapes {
            for damage in 0...2 {
                for indexed in [false, true] {
                    for trigger in RetryQueue.DrainTrigger.allCases {
                        let folder = try seed(audio, shape: shape, indexed: indexed, damage: damage)
                        let before = await endpoint.requests.count
                        await scanner.scanAndRecover()
                        let afterScan = await endpoint.requests.count
                        XCTAssertEqual(afterScan, before)
                        let item = try XCTUnwrap(SessionMeta.read(from: folder))
                        store.reindex()
                        XCTAssertEqual(item.id, SessionMeta.read(from: folder)?.id)
                        await queue.drain(trigger: trigger)
                        let actual = await endpoint.requests
                        let sent = actual.count - before
                        if sent > 0 {
                            XCTAssertEqual(actual.last?.provider, .gemini)
                            XCTAssertEqual(actual.last?.wasAskedForAgain, false)
                            XCTAssertEqual(SessionMeta.read(from: folder)?.status, .recovered)
                            requests += sent
                            if shape.1 == "local_model" { local += sent }
                            if first.count < 2 { first.append("\(shape.1 ?? "no code") damage=\(damage) indexed=\(indexed) \(trigger)") }
                        }
                        await queue.drain(trigger: trigger)
                        repeated += await endpoint.requests.count - before - sent
                        XCTAssertEqual(other.callCount, 0)
                        total += 1
                        try clean(folder)
                    }
                }
            }
        }
        XCTAssertEqual(total, 240)
        XCTAssertEqual(repeated, 0)
        XCTAssertEqual(requests, 0, "\(requests)/\(total) unexpected automatic calls, \(local) local. \(first)")
    }

    func testOriginalDestinationAndExplicitSalvageRetriesStillWork() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let audio = try fixture()
        let endpoint = try Recorder(audio)
        for shape in shapes {
            for damage in 0...2 {
                for trigger in RetryQueue.DrainTrigger.allCases {
                    let folder = try seed(audio, shape: shape, indexed: true, damage: damage)
                    let original: SettingsStore.TranscriptionProvider = shape.1 == "local_model" ? .parakeet : .openAI
                    let selected: SettingsStore.TranscriptionProvider = damage == 0 ? original : .gemini
                    let queue = RetryQueue(store: store, transcription: endpoint, isOnline: { true },
                                           audioRetentionDays: { 0 }, currentProvider: { selected })
                    let before = await endpoint.requests.count
                    store.reindex()
                    let expected: Bool
                    if damage == 0 {
                        expected = switch shape.1 {
                        case "offline", "local_model", "timeout": true
                        case "auth": trigger == .launch || trigger == .apiKeyChanged
                        case "model": trigger == .apiKeyChanged || trigger == .transcriptionConfigChanged
                        default: false
                        }
                    } else {
                        let outcome = await queue.retrySingle(record(folder))
                        XCTAssertEqual(outcome, .recovered)
                        expected = true
                    }
                    await queue.drain(trigger: trigger)
                    let calls = await endpoint.requests
                    XCTAssertEqual(calls.count - before, expected ? 1 : 0)
                    if expected {
                        XCTAssertEqual(calls.last?.provider, selected)
                        XCTAssertEqual(calls.last?.wasAskedForAgain, damage != 0)
                    }
                    try clean(folder)
                }
            }
        }
        let count = await endpoint.requests.count
        XCTAssertEqual(count, 96)
    }

    func testRebuildingAFolderTwiceKeepsOneRowAndOneDeleteTarget() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let audio = try fixture()
        var duplicates = 0, leftovers = 0, total = 0
        for shape in shapes {
            for damage in 0...2 {
                for indexed in [false, true] {
                    let folder = try seed(audio, shape: shape, indexed: indexed, damage: damage)
                    let prior = store.records().first
                    store.reindex()
                    let once = store.records().map(\.id).sorted()
                    if let prior {
                        XCTAssertEqual(once, [prior.id])
                        XCTAssertEqual(meta(folder).rawTranscript, prior.rawTranscript)
                        XCTAssertEqual(meta(folder).cleanedTranscript, prior.cleanedTranscript)
                    }
                    store.reindex()
                    let rows = store.records()
                    XCTAssertFalse(rows.isEmpty)
                    XCTAssertEqual(once, rows.map(\.id).sorted())
                    XCTAssertTrue(rows.allSatisfy { $0.folderURL.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path })
                    if rows.count != 1 { duplicates += 1 }
                    XCTAssertTrue(store.delete(id: record(folder).id, removeFolder: true))
                    XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
                    if !store.records().isEmpty { leftovers += 1 }
                    try clean(folder)
                    total += 1
                }
            }
        }
        XCTAssertEqual(total, 60)
        XCTAssertTrue(duplicates == 0 && leftovers == 0, "\(duplicates)/\(total) duplicate rows, \(leftovers) leftovers after delete")
    }

    nonisolated private static func steps(_ script: Substring, history: HistoryStore, days: Int, now: Date) {
        for letter in script {
            if letter == "W" { RetentionPolicy(audioRetentionDays: days).purgeExpiredAudio(now: now) }
            else {
                XCTAssertEqual(letter, "I")
                history.reindex()
            }
        }
    }

    func testManualRetrySweepAndReindexOrders() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let lines = try XCTUnwrap(ProcessInfo.processInfo.environment["JOT_REINDEX_CASES"]).split(separator: "\n")
        XCTAssertEqual(lines.count, 324)
        let history = try XCTUnwrap(store)
        let source = try fixture()
        let queue = makeQueue()
        var mismatches = [String]()
        let now = clock
        for line in lines {
            let fields = line.split(separator: " ")
            let prior = fields[0], reply = String(fields[1]), order = fields[3]
            let days = try XCTUnwrap(Int(fields[2]))
            retentionDays = days
            let folder = try seed(source, shape: (prior == "none" ? .failed : .inserted,
                                                   prior == "part" ? "partial" : nil,
                                                   prior == "none" ? nil : String(prior)),
                                  indexed: true, damage: 0)
            let start = try XCTUnwrap(order.firstIndex(of: "S"))
            let end = try XCTUnwrap(order.firstIndex(of: "R"))
            let during = order[order.index(after: start)..<end]
            Self.steps(order[..<start], history: history, days: days, now: now)
            let row = record(folder)
            let before = stub.callCount
            stub.answer(folder) { url in
                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
                Self.steps(during, history: history, days: days, now: now)
                if reply == "timeout" { throw TranscriptionError.timeout }
                return TranscriptionResult(rawTranscript: reply, cleanedTranscript: reply, modelID: "test",
                                           isPartial: reply == "longer")
            }
            let outcome = await queue.retrySingle(row)
            let calls = stub.callCount - before
            if calls == 0 { Self.steps(during, history: history, days: days, now: now) }
            Self.steps(order[order.index(after: end)...], history: history, days: days, now: now)
            history.reindex()
            let persisted = try XCTUnwrap(SessionMeta.read(from: folder))
            let rows = history.records()
            XCTAssertEqual(rows.map(\.id), [row.id])
            XCTAssertEqual(rows.first?.rawTranscript, persisted.rawTranscript)
            XCTAssertEqual(rows.first?.cleanedTranscript, persisted.cleanedTranscript)
            XCTAssertEqual(rows.first?.isPartial, persisted.isPartial)
            let kind: String = switch outcome {
            case .recovered: "full"
            case .recoveredPartly: "partial"
            case .failedKeptText: "kept"
            case .audioGone(hasText: true): "gone"
            case .failed: "failed"
            default: "unexpected"
            }
            let audio = FileManager.default.fileExists(atPath: FileLayout.audioCAF(in: folder).path)
            if calls != (fields[4] == "1" ? 1 : 0) || audio != (fields[5] == "1")
                || (persisted.rawTranscript ?? "none") != fields[6] || persisted.isPartial != (fields[7] == "1") || kind != fields[8] {
                mismatches.append("\(line) -> \(calls) \(audio) \(persisted.rawTranscript ?? "none") \(persisted.isPartial) \(kind)")
            }
            try clean(folder)
        }
        XCTAssertTrue(mismatches.isEmpty, "\(mismatches.count)/324 mismatches: \(mismatches.prefix(3))")
    }
}
