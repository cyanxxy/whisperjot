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

import Synchronization
import XCTest
@testable import JotCore

// Only verification/durability/processes.py runs this worker. It starts
// a separate XCTest process per cut. No system microphone or server.
private final class BoundarySink: LiveTranscribing {
    let packets = Mutex(Data())
    var partials: AsyncStream<String> { AsyncStream { $0.finish() } }
    func begin() async throws {}
    func enqueue(_ pcm: Data) { packets.withLock { $0.append(pcm) } }
    func finish(deadline: TimeInterval, framesWritten: Int64) async -> TranscriptionResult? { nil }
    func abort() async {}
}

@MainActor
final class CaptureExitWorker: XCTestCase {
    func root() throws -> URL {
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["JOT_EXIT_ROOT"])
        let root = URL(fileURLWithPath: path, isDirectory: true)
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("fixture").path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return root
    }

    func testRecord() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["JOT_EXIT_MODE"] == "record")
        let folder = try root()
        let frames = try XCTUnwrap(Int(env["JOT_EXIT_FRAMES"] ?? ""))
        let closed = env["JOT_EXIT_CLOSE"] == "1"
        FileLayout.overrideRoot = folder
        defer { FileLayout.overrideRoot = nil }
        let samples = Array(Speech.samples(seconds: Double(frames + 1) / 16000, cutOff: true).prefix(frames))
        let expected = samples.withUnsafeBytes { Data($0) }
        let microphones = ScriptedMicrophones([.speaking(samples)])
        let engine = AudioCaptureEngine(makeGraph: { microphones.next() })
        let sink = BoundarySink()
        let batch = ScriptedTranscription()
        let coordinator = DictationCoordinator(
            audioFactory: { engine }, transcription: batch, insertion: DictationCoordinatorTests.FakeInserter(),
            noiseHandlingEnabled: { false }, currentProvider: { .gemini }, secureInputActive: { false },
            makeLiveSession: { _, _ in sink })
        XCTAssertTrue(coordinator.handle(.begin))
        let session = try XCTUnwrap(coordinator.activeSessionFolder)
        let deadline = Date().addingTimeInterval(6)
        while sink.packets.withLock({ $0.count }) < expected.count && Date() < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        let sent = sink.packets.withLock { $0 }
        guard sent == expected else { return XCTFail("forwarded \(sent.count) of \(expected.count) bytes") }
        if closed { await coordinator.prepareForTermination() }
        XCTAssertEqual(batch.callCount, 0)
        let metadata = try XCTUnwrap(SessionMeta.read(from: session))
        guard metadata.status == (closed ? .recorded : .recording) else {
            return XCTFail("unexpected status \(metadata.status)")
        }
        try sent.write(to: folder.appendingPathComponent("sent.pcm"))
        if !closed {
            // Keep the entire object graph live at the handoff. The driver
            // terminates only this child, after checking the matching PID.
            withExtendedLifetime((engine, coordinator)) {
                Self.awaitExit("AT_SINK")
            }
        }
    }

    // Apple FileHandle.readData(ofLength:) (checked 2026-12-26). Block
    // this worker at the exact callback until its parent stops it.
    nonisolated static func awaitExit(_ marker: String) {
        let ready = "\(marker) \(ProcessInfo.processInfo.processIdentifier)\n"
        FileHandle.standardOutput.write(Data(ready.utf8))
        _ = FileHandle.standardInput.readData(ofLength: 1)
        XCTFail("driver returned before the process boundary")
    }

    func testRecover() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["JOT_EXIT_MODE"] == "recover")
        let base = try root()
        let entries = try FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
            .filter { $0.hasDirectoryPath }
        XCTAssertEqual(entries.count, Int(env["JOT_EXIT_COUNT"] ?? ""))
        defer { FileLayout.overrideRoot = nil }
        var mismatches = [String]()
        var lostFLAC = [String]()
        for folder in entries.sorted(by: { $0.path < $1.path }) {
            FileLayout.overrideRoot = folder
            let session = try XCTUnwrap(FileLayout.sessionFolders().first)
            let meta = try XCTUnwrap(SessionMeta.read(from: session))
            XCTAssertNotEqual(meta.runID, SessionMeta.currentRunID)
            let expected = try Data(contentsOf: folder.appendingPathComponent("sent.pcm"))
            let bytes = try Data(contentsOf: FileLayout.audioCAF(in: session))
            let db = try HistoryStore(databaseURL: folder.appendingPathComponent("history.sqlite"))
            let seen = Mutex(Data())
            let batch = ScriptedTranscription { url in
                // Use the shipping WAV loop. A single AVAudioFile.read can
                // legitimately return fewer frames than requested.
                let decoded = Data(try WAVEncoder.encode(cafURL: url).dropFirst(44))
                seen.withLock { $0 = decoded }
                guard !decoded.isEmpty else { throw TranscriptionError.emptyTranscript }
                return TranscriptionResult(rawTranscript: "read", cleanedTranscript: "read", modelID: "test")
            }
            let scanner = RecoveryScanner(store: db, transcription: batch, audioRetentionDays: { 0 }, currentProvider: { .gemini })
            await scanner.scanAndRecover()
            await scanner.scanAndRecover()
            let actual = seen.withLock { $0 }
            let row = try XCTUnwrap(db.record(id: meta.id.uuidString))
            let detail = "\(folder.lastPathComponent) sent=\(expected.count / 2) recovered=\(actual.count / 2) bytes=\(bytes.count) status=\(row.status) calls=\(batch.callCount)"
            let source = FileLayout.audioCAF(in: session)
            let reference = expected.withUnsafeBytes { bytes in
                bytes.bindMemory(to: Int16.self).map { Float($0) / 32768 }
            }
            XCTAssertEqual(try GGUFEngine.samples(of: source), reference, detail)
            let compressed = try AudioUpload.flac(from: source)
            if compressed.count <= 42 {
                lostFLAC.append(folder.lastPathComponent)
            } else {
                let copy = folder.appendingPathComponent("batch.flac")
                try compressed.write(to: copy)
                XCTAssertEqual(try GGUFEngine.samples(of: copy), reference, detail)
            }
            print("CAF \(detail) FLAC=\(compressed.count)")
            if batch.callCount != 1 || actual != expected || row.status != "recovered" || row.displayText != "read" {
                mismatches.append(detail)
            }
            XCTAssertEqual(try Data(contentsOf: FileLayout.audioCAF(in: session)), bytes)
        }
        print("FLAC_EMPTY " + lostFLAC.joined(separator: ","))
        XCTAssertTrue(lostFLAC.isEmpty, "no FLAC audio for \(lostFLAC)")
        XCTAssertTrue(mismatches.isEmpty, "\(mismatches.count) failed CAF transfers: \(mismatches.joined(separator: " | "))")
    }
}

@MainActor
final class DurabilityVerificationTests: RetryFixture {
    func testEveryLiveCallbackHasTheSamePrefixInTheOpenMaster() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        struct Trace {
            var sent = Data()
            var calls = 0
            var diverged = [Int]()
        }
        let trace = Mutex(Trace())
        let source = Array(Speech.samples(seconds: 4.1, cutOff: true).prefix(64_001))
        let microphones = ScriptedMicrophones([.speaking(source)])
        let engine = AudioCaptureEngine(makeGraph: { microphones.next() })
        let file = root.appendingPathComponent("audio.caf")
        // Test instrumentation on the serial write queue. Reopen the
        // synthetic CAF here, before the next packet can change the file.
        try engine.start(writingTo: file) { packet in
            let snapshot = try? WAVEncoder.encode(cafURL: file)
            trace.withLock { state in
                state.sent.append(packet)
                state.calls += 1
                if snapshot?.dropFirst(44) != state.sent { state.diverged.append(state.calls) }
            }
        }
        let limit = Date().addingTimeInterval(6)
        while !microphones.finished && Date() < limit { try await Task.sleep(for: .milliseconds(2)) }
        let result = await engine.stop()
        XCTAssertTrue(microphones.finished)
        XCTAssertEqual(result.framesWritten, Int64(source.count))
        let recorded = trace.withLock { $0 }
        XCTAssertEqual(recorded.calls, 41)
        XCTAssertEqual(recorded.sent, source.withUnsafeBytes { Data($0) })
        XCTAssertEqual(Data(try WAVEncoder.encode(cafURL: file).dropFirst(44)), recorded.sent)
        XCTAssertEqual(recorded.diverged, [])
    }
}
