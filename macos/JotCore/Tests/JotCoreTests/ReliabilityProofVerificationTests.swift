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

private struct ReliabilityCases: Decodable {
    struct Scan: Decodable {
        struct Row: Decodable {
            let kind, saved, status: String
            let permit: [UInt8]?
        }
        let rows: [Row]
        let expected: [Int]
    }
    struct Drain: Decodable {
        let trigger, code, saved, action: String
        let attempts, age: Int
        let words, audio: Bool
    }
    struct Retention: Decodable {
        let days: Int
        let words, short, silent, purge: Bool
        let change: String
    }
    struct Stream: Decodable {
        let sizes, retained: [Int]
        let take, accepted, dropped: Int
    }
    let recovery: [Scan]
    let drain: [Drain]
    let retention: [Retention]
    let streams: [Stream]

    static func load() throws -> Self {
        let path = ProcessInfo.processInfo.environment["JOT_RELIABILITY_PROOFS"]
        try XCTSkipIf(path == nil, "Run scripts/verify-dictation.sh for the Lean reliability fixtures")
        let data = try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(path)))
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

@MainActor
final class ReliabilityProofVerificationTests: RetryFixture {
    func testRecoverySlotAndPermitAcrossRelaunch() async throws {
        let scans = try ReliabilityCases.load().recovery
        XCTAssertEqual(scans.count, 121)
        let scanner = RecoveryScanner(store: store, transcription: stub, audioRetentionDays: { 0 },
                                      currentProvider: { .gemini })
        for scan in scans {
            var folders: [URL] = []
            for (index, row) in scan.rows.enumerated() {
                let folder = try makeRow(row.kind == "cancelled" ? .cancelled : .recorded,
                                         transcript: row.kind == "stored" ? "original" : nil,
                                         audio: row.kind != "noAudio", age: Double(60 * (index + 1)))
                folders.append(folder)
                var saved = meta(folder)
                saved.provider = row.saved == "legacy" ? nil : row.saved
                saved.runID = row.kind == "live" ? SessionMeta.currentRunID : UUID()
                saved.requiresRecoveryPermit = row.kind == "legacy" ? nil : true
                // SessionMeta.read requires the exact byte [1]. Also try a
                // missing file, a revoked file and a valid prefix with junk.
                if let permit = row.permit {
                    try Data(permit).write(to: folder.appendingPathComponent("auto-recover"))
                }
                XCTAssertTrue(saved.write(to: folder))
            }
            let before = stub.callCount
            let trace = scan.rows.map(\.kind).joined(separator: ", ")
            for _ in 0..<2 {
                await scanner.scanAndRecover()
                XCTAssertEqual(Array(stub.calls.dropFirst(before)),
                               scan.expected.map { folders[$0].lastPathComponent }, trace)
                for (folder, row) in zip(folders, scan.rows) {
                    let result = meta(folder)
                    XCTAssertEqual(result.status.rawValue, row.status, trace)
                    if row.status == "queuedForRetry" { XCTAssertEqual(result.errorCode, "recovered", trace) }
                    if row.kind == "stored" { XCTAssertEqual(result.rawTranscript, "original", trace) }
                }
                XCTAssertTrue(store.retryableRecords().isEmpty, trace)
            }
            XCTAssertTrue(store.deleteAll(removeFolders: true))
        }
    }

    func testAutomaticDrainAtBothBudgetLimits() async throws {
        let rows = try ReliabilityCases.load().drain
        XCTAssertEqual(rows.count, 256)
        // SessionMeta persists timestamps at whole-second precision.
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let queue = RetryQueue(store: store, transcription: stub, isOnline: { true }, now: { now },
                               audioRetentionDays: { 0 }, currentProvider: { .gemini })
        for row in rows {
            let trigger = try XCTUnwrap(RetryQueue.DrainTrigger.allCases.first { String(describing: $0) == row.trigger })
            let queued = row.code == "queued" || row.code == "manual"
            let code = queued ? (row.code == "manual" ? "recovered" : "offline") : row.code
            let folder = try makeRow(queued ? .queuedForRetry : .failed, code: code,
                                     transcript: row.words ? "saved" : nil, audio: row.audio)
            var saved = meta(folder)
            saved.provider = row.saved == "legacy" ? nil : row.saved
            saved.retryAttempts = row.attempts
            saved.firstRetryAt = now.addingTimeInterval(-Double(row.age))
            saved.lastRetryAt = now
            XCTAssertTrue(saved.write(to: folder))
            store.upsert(meta: saved, folder: folder)
            let before = stub.callCount
            await queue.drain(trigger: trigger)
            let result = meta(folder)
            let trace = String(describing: row)
            XCTAssertEqual(stub.callCount - before, row.action == "send" ? 1 : 0, trace)
            XCTAssertEqual(result.provider, saved.provider, trace)
            switch row.action {
            case "send", "surface":
                XCTAssertEqual(result.status, .recovered, trace)
                XCTAssertEqual(result.rawTranscript, row.words ? "saved" : "hello", trace)
            case "exhausted", "missing":
                XCTAssertEqual(result.status, .failed, trace)
                XCTAssertEqual(result.errorCode, row.action == "missing" ? "audio_purged" : "retry_exhausted", trace)
            case "skip":
                XCTAssertEqual(result.status, saved.status, trace)
                XCTAssertEqual(result.errorCode, code, trace)
                XCTAssertEqual(result.retryAttempts, saved.retryAttempts, trace)
            default: XCTFail(trace)
            }
            XCTAssertTrue(store.delete(id: saved.id.uuidString, removeFolder: true))
        }
    }

    func testImmediatePurgeRequiresTheMatchingDurableCopy() throws {
        let rows = try ReliabilityCases.load().retention
        XCTAssertEqual(rows.count, 168)
        for row in rows {
            let folder = try makeRow(row.silent ? .silent : .inserted, code: row.short ? "partial" : nil,
                                     transcript: row.words ? "words" : nil)
            var memory = meta(folder)
            memory.cleanedTranscript = "clean"
            var disk = memory
            switch row.change {
            case "same", "missing": break
            case "id": disk.id = UUID()
            case "raw": disk.rawTranscript = "other"
            case "clean": disk.cleanedTranscript = "other"
            case "partial": disk.errorCode = row.short ? nil : "partial"
            case "silent": disk.status = row.silent ? .inserted : .silent
            default: XCTFail(row.change)
            }
            if row.change == "missing" {
                try FileManager.default.removeItem(at: FileLayout.metaJSON(in: folder))
            } else {
                XCTAssertTrue(disk.write(to: folder))
            }
            try Data([1]).write(to: FileLayout.audioFLAC(in: folder))
            RetentionPolicy.purgeAudioIfNeverKeep(meta: memory, folder: folder, audioRetentionDays: row.days)
            for url in [FileLayout.audioCAF(in: folder), FileLayout.audioFLAC(in: folder)] {
                XCTAssertEqual(FileManager.default.fileExists(atPath: url.path), !row.purge, "\(row)")
            }
            XCTAssertTrue(store.delete(id: memory.id.uuidString, removeFolder: true))
        }
    }

    func testNewAudioDuringAnOutstandingSend() throws {
        let rows = try ReliabilityCases.load().streams
        XCTAssertEqual(rows.count, 48)
        for row in rows {
            let packets = row.sizes.enumerated().map { Data(repeating: UInt8($0.offset), count: $0.element) }
            let ring = PCMRing(seconds: 1)
            for packet in packets.prefix(2) { ring.append(packet) }
            let sending = ring.drain()
            XCTAssertEqual(sending, Array(packets.prefix(2)))
            for packet in packets.dropFirst(2) { ring.append(packet) }
            XCTAssertEqual(ring.acceptedBytes, 0)
            for packet in sending.prefix(row.take) { ring.markAccepted(packet.count) }
            let recent = ring.drain()
            XCTAssertEqual(recent, row.retained.map { packets[$0] })
            for packet in recent { ring.markAccepted(packet.count) }
            XCTAssertEqual(ring.acceptedBytes, Int64(row.accepted))
            XCTAssertEqual(ring.droppedChunks, row.dropped)
            XCTAssertEqual(ring.didDrop, row.dropped > 0)
            XCTAssertEqual(ring.acceptedBytes == row.sizes.reduce(0, +), row.take == 2 && row.dropped == 0)
        }
    }
}
