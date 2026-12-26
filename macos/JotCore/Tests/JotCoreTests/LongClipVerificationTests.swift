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

import AVFoundation
import XCTest
@testable import JotCore

final class LongClipVerificationTests: XCTestCase {
    private struct PieceFailure: Error {}

    func testPartitionBoundariesAndLatestQuietTie() throws {
        for n in 0...128 {
            let samples = [Float](repeating: 0.25, count: n)
            for window in 1...96 {
                var cursor = 0
                for piece in LongClip.pieces(of: samples, window: window) {
                    guard piece.lowerBound == cursor, piece.count > 0, piece.count <= window else {
                        return XCTFail("n=\(n), window=\(window), cursor=\(cursor), piece=\(piece)")
                    }
                    cursor = piece.upperBound
                }
                XCTAssertEqual(cursor, n)
            }
        }
        for window in [24_000, 32_001, 159_999, 160_000, 160_001, 480_000, 560_000] {
            let start = window - min(window / 2, 80_000)
            for gap in [0, 1, 1_599, 1_600, 3_200] {
                var samples = [Float](repeating: 0.25, count: window + 1)
                let last = window - 1_600 - gap
                for offset in [start, last] {
                    for i in offset..<(offset + 1_600) { samples[i] = 0 }
                }
                let pieces = LongClip.pieces(of: samples, window: window)
                let cut = last + 800
                XCTAssertEqual(pieces, [0..<cut, cut..<samples.count])
            }
        }
    }

    func testEveryThreePieceAndSingleSplitOutcome() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipIf(env["JOT_VERIFY"] != "1", "Run scripts/verify.sh for the generated decode scripts")
        let cases = try XCTUnwrap(env["JOT_CLIP_CASES"]).split(separator: "\n")
        XCTAssertEqual(cases.count, 225)
        // Constant energy chooses the last candidate. Sign changes at
        // predicted boundaries independently identify each piece.
        var joined = [Float](repeating: 0.25, count: 70_400)
        joined[23_200] = -0.25
        joined[46_401] = -0.25
        var split = [Float](repeating: 0.25, count: 320_000)
        split[199_200] = -0.25
        for line in cases {
            let fields = line.split(separator: " ")
            let joining = fields[0] == "join"
            let script = Array(fields[1])
            var index = 0
            let observed: String
            do {
                let result = try LongClip.transcribe(joining ? joined : split, window: joining ? 24_000 : nil) { piece in
                    if !joining && piece.count == split.count {
                        return .init(text: String(fields[0]), stoppedEarly: true)
                    }
                    guard index < script.count else {
                        XCTFail("Extra model call in \(line)")
                        throw PieceFailure()
                    }
                    defer { index += 1 }
                    XCTAssertEqual(piece.count, joining ? 24_000 : (index == 0 ? 199_200 : 120_800), String(line))
                    XCTAssertEqual(piece[0] < 0, index == 1, String(line))
                    XCTAssertEqual(piece[1] < 0, index == 2, String(line))
                    if joining && index < 2 { XCTAssertTrue(piece.suffix(800).allSatisfy { $0 == 0 }) }
                    switch script[index] {
                    case "C", "P": return .init(text: ["a", "b", "c"][index], stoppedEarly: script[index] == "P")
                    case "E": return .init(text: "", stoppedEarly: false)
                    case "X": throw CancellationError()
                    case "F": throw PieceFailure()
                    default:
                        XCTFail("Invalid decoder action in \(line)")
                        throw PieceFailure()
                    }
                }
                observed = (result.stoppedEarly ? "partial:" : "complete:") + result.text.replacingOccurrences(of: " ", with: "_")
            } catch is CancellationError {
                observed = "cancel"
            } catch is PieceFailure {
                observed = "failure"
            }
            XCTAssertEqual(observed, String(fields[2]), String(line))
            XCTAssertEqual(index, (script.firstIndex(of: "X").map { $0 + 1 }) ?? script.count, String(line))
        }
    }

    func testRecoveryBudgetAccountsForLaterPiecesAtEachDepth() throws {
        let samples = [Float](repeating: 0.25, count: 960_000)
        for mask in 0..<8 {
            var budget: [Int] = []
            var counts: [Int] = []
            let result = try LongClip.transcribe(samples, window: nil, canAfford: { count in
                defer { budget.append(count) }
                return mask & (1 << budget.count) != 0
            }) { piece in
                counts.append(piece.count)
                return .init(text: "x", stoppedEarly: piece.count >= 320_000)
            }
            var expected = [960_000]
            if mask & 1 != 0 {
                expected.append(519_200)
                if mask & 2 != 0 { expected += [298_800, 220_400] }
                expected.append(440_800)
                if mask & 4 != 0 { expected += [259_600, 181_200] }
            }
            XCTAssertEqual(counts, expected)
            XCTAssertEqual(budget, mask & 1 == 0 ? [960_000] : [960_000, 960_000, 440_800])
            XCTAssertEqual(result.stoppedEarly, mask != 7)
        }
    }
}

@MainActor
final class PartialHistoryVerificationTests: RetryFixture {
    private struct ScriptedEngine: TranscriptionEngine {
        let missMiddle: Bool
        let modelID = "scripted-local"
        let answersTheSameTwice = true

        func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
            try await transcript(cafURL: cafURL, keywords: keywords, deadline: deadline).text
        }

        func transcript(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> EngineTranscript {
            let samples = try GGUFEngine.samples(of: cafURL)
            XCTAssertEqual(samples.count, 960_000)
            var index = 0
            let result = try await GGUFRuntime.runPieces(samples, window: 400_000, until: .now + .seconds(deadline)) { _, _ in
                defer { index += 1 }
                return .init(text: ["first", missMiddle ? "" : "middle", "last"][index], stoppedEarly: false)
            }
            return EngineTranscript(text: result.text, isPartial: result.stoppedEarly)
        }
    }

    func testMissingVoicedPiecePreservesAudioUntilCompleteRetry() async throws {
        let folder = try makeRow(.failed, audio: false)
        let audio = FileLayout.audioCAF(in: folder)
        // AVAudioFile init(forWriting:settings:commonFormat:interleaved:),
        // Apple, checked 2026-12-26. Close the file before the first retry.
        do {
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                                     channels: 1, interleaved: true))
            let file = try AVAudioFile(forWriting: audio, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960_000))
            buffer.frameLength = buffer.frameCapacity
            let channel = try XCTUnwrap(buffer.int16ChannelData)
            channel[0].update(repeating: 8192, count: Int(buffer.frameLength))
            try file.write(from: buffer)
        }
        let original = try Data(contentsOf: audio)
        for missing in [true, false] {
            let engine = ScriptedEngine(missMiddle: missing)
            let queue = RetryQueue(store: store, transcription: EngineTranscriptionService(engine: engine),
                                   isOnline: { false }, audioRetentionDays: { -1 }, currentProvider: { .gguf })
            let outcome = await queue.retrySingle(record(folder))
            XCTAssertEqual(outcome, missing ? .recoveredPartly : .recovered)
            store.reindex()
            let saved = try XCTUnwrap(store.records().first)
            XCTAssertEqual(saved.rawTranscript, missing ? "first last" : "first middle last")
            XCTAssertEqual(saved.isPartial, missing)
            if missing {
                XCTAssertEqual(try Data(contentsOf: audio), original)
            } else {
                XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
            }
        }
    }

    func testAcceptedRetriesSurviveReindex() async throws {
        try await checkRetry(refuseWrite: false)
    }

    func testAcceptedRetriesSurviveRefusedMetadataWrite() async throws {
        try await checkRetry(refuseWrite: true)
    }

    private func checkRetry(refuseWrite: Bool) async throws {
        for days in [-1, 0] {
            retentionDays = days
            let queue = makeQueue()
            for old in ["absent", "partial", "complete"] {
                for partial in [true, false] {
                    let folder = try makeRow(old == "absent" ? .failed : .inserted,
                        code: old == "partial" ? SessionMeta.partialTranscriptCode : nil,
                        transcript: old == "absent" ? nil : "old")
                    let row = record(folder)
                    let audio = FileLayout.audioCAF(in: folder)
                    stub.answer(folder) { _ in
                        TranscriptionResult(rawTranscript: "new words", cleanedTranscript: "New words.", modelID: "stub", isPartial: partial)
                    }
                    // FileAttributeKey.immutable (Apple, checked 2026-12-26).
                    // Block only replacement of the temporary metadata file.
                    // Making its folder read-only would also prevent audio purge.
                    let fm = FileManager.default
                    let outcome: RetryQueue.RetryOutcome
                    if refuseWrite {
                        let path = FileLayout.metaJSON(in: folder).path
                        try fm.setAttributes([.immutable: true], ofItemAtPath: path)
                        defer { XCTAssertNoThrow(try fm.setAttributes([.immutable: false], ofItemAtPath: path)) }
                        outcome = await queue.retrySingle(row)
                        XCTAssertEqual(meta(folder).rawTranscript, row.rawTranscript)
                    } else {
                        outcome = await queue.retrySingle(row)
                    }
                    let trace = "days=\(days), old=\(old), partial=\(partial), outcome=\(outcome)"
                    let accepted = outcome == .recovered || outcome == .recoveredPartly
                    if refuseWrite {
                        XCTAssertEqual(outcome, partial && old == "complete" ? .failedKeptText : .saveFailed, trace)
                    } else {
                        XCTAssertEqual(accepted, !(partial && old == "complete"), trace)
                    }
                    let expected = accepted ? "new words" : row.rawTranscript
                    let flagged = accepted ? partial : row.isPartial
                    XCTAssertEqual(try store.record(id: row.id)?.rawTranscript, expected, trace)
                    if partial || refuseWrite || days == 0 {
                        XCTAssertTrue(fm.fileExists(atPath: audio.path), trace)
                    } else {
                        XCTAssertFalse(fm.fileExists(atPath: audio.path), trace)
                    }
                    store.reindex()
                    let saved = try store.record(id: row.id)
                    XCTAssertEqual(saved?.rawTranscript, expected, trace)
                    XCTAssertEqual(saved?.isPartial, flagged, trace)
                    XCTAssertTrue(store.delete(id: row.id, removeFolder: true))
                }
            }
        }
    }
}
