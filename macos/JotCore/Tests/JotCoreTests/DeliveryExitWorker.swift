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

private struct DeliveryCase: Decodable, Sendable {
    struct Snapshot: Decodable, Sendable {
        let status: String?
        let index: String?
        let text: String?
        let indexText: String?
        let audio: Bool
    }
    let cut: String
    let partial: Bool
    let never: Bool
    let switched: Bool
    let before: Snapshot
    let after: Snapshot
    let calls: Int

    var retention: Int { never ? -1 : 0 }
    var indexOnly: Bool { cut == "indexOnly" || cut == "indexOnlyReceipt" }
    var refused: Bool { cut == "rescued" || cut == "rescuedReceipt" || indexOnly }

    static func read(_ root: URL) throws -> Self {
        let data = try Data(contentsOf: root.appendingPathComponent("case.json"))
        return try JSONDecoder().decode(Self.self, from: data)
    }

    func stop(at point: String) {
        if cut == point { CaptureExitWorker.awaitExit("AT_DELIVERY") }
    }
}

extension CaptureExitWorker {
    func testDeliver() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_EXIT_MODE"] == "deliver")
        let root = try root()
        let script = try DeliveryCase.read(root)
        FileLayout.overrideRoot = root
        defer { FileLayout.overrideRoot = nil }
        let db = try HistoryStore.standard()
        let samples = Speech.samples(seconds: 1)
        let microphones = ScriptedMicrophones([.speaking(samples)])
        let engine = AudioCaptureEngine(makeGraph: { microphones.next() })
        let endpoint = ScriptedTranscription { url in
            let bytes = try WAVEncoder.encode(cafURL: url).dropFirst(44)
            guard bytes == samples.withUnsafeBytes({ Data($0) }) else { throw TranscriptionError.emptyTranscript }
            script.stop(at: "request")
            return TranscriptionResult(rawTranscript: "raw", cleanedTranscript: "clean", modelID: "test",
                                       isPartial: script.partial)
        }
        let inserter = DictationCoordinatorTests.FakeInserter()
        switch script.cut {
        case "heldSecure": inserter.outcome = .blockedSecureField
        case "awaitingChip": inserter.outcome = .frontmostChanged
        case "copiedToClipboard": inserter.outcome = .fellBackToClipboard
        default: inserter.outcome = .inserted
        }
        let coordinator = DictationCoordinator(
            audioFactory: { engine }, transcription: endpoint, insertion: inserter,
            noiseHandlingEnabled: { false }, currentProvider: { .gemini }, secureInputActive: { false })
        XCTAssertTrue(coordinator.handle(.begin))
        let folder = try XCTUnwrap(coordinator.activeSessionFolder)
        let id = try XCTUnwrap(SessionMeta.read(from: folder)).id.uuidString
        try Data(id.utf8).write(to: root.appendingPathComponent("id"))

        // Apple FileManager.setAttributes (checked 2026-12-26). Only the
        // synthetic recording folder is read-only, for one replacement.
        @MainActor func writable(_ enabled: Bool) {
            XCTAssertNoThrow(try FileManager.default.setAttributes(
                [.posixPermissions: enabled ? 0o755 : 0o555], ofItemAtPath: folder.path))
        }
        coordinator.onSessionUpdate = { meta, path in
            if meta.status == .transcribing { script.stop(at: "saved") }
            db.upsert(meta: meta, folder: path, checkFolder: true)
            if meta.status == .transcribing { script.stop(at: "indexed") }
            RetentionPolicy.purgeAudioIfNeverKeep(meta: meta, folder: path, audioRetentionDays: script.retention)
            if script.refused && meta.status == .recorded { writable(false) }
        }
        inserter.during = {
            script.stop(at: "placing")
            if script.refused {
                if !script.indexOnly { writable(true) }
                guard let disk = SessionMeta.read(from: folder), disk.status == .recorded,
                      disk.rawTranscript == nil, FileManager.default.fileExists(atPath: FileLayout.audioCAF(in: folder).path)
                else { return XCTFail("Expected a refused write with the original recording intact") }
            }
            guard let row = db.records().first, row.id == id, row.rawTranscript == "raw",
                  row.cleanedTranscript == "clean", row.isPartial == script.partial else {
                return XCTFail("Expected the indexed transcript before delivery")
            }
            if script.indexOnly {
                script.stop(at: "indexOnly")
            } else if script.cut == "deleted" {
                XCTAssertTrue(db.delete(id: id, removeFolder: true))
                script.stop(at: "deleted")
            } else if script.cut == "edited" || script.refused {
                XCTAssertTrue(db.updateTranscript(of: row, to: "fixed"))
                script.stop(at: "edited")
                script.stop(at: "rescued")
            }
        }
        let deadline = Date().addingTimeInterval(8)
        while !microphones.finished && Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
        coordinator.handle(.finalize)
        while !coordinator.state.isTerminal && Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
        guard coordinator.state.isTerminal, inserter.insertedText == "clean", inserter.allowedSubmit == !script.partial,
              endpoint.callCount == 1 else { return XCTFail("Did not reach the delivery receipt") }
        guard let status = SessionMeta.read(from: folder)?.status else { return XCTFail("Missing receipt") }
        if script.indexOnly {
            XCTAssertEqual(status, .recorded)
            script.stop(at: "indexOnlyReceipt")
        }
        script.stop(at: script.refused ? "rescuedReceipt" : status.rawValue)
        XCTFail("Missed delivery cut \(script.cut)")
    }

    func testRelaunch() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["JOT_EXIT_MODE"] == "relaunch")
        let base = try root()
        let count = try XCTUnwrap(Int(env["JOT_EXIT_COUNT"] ?? ""))
        defer { FileLayout.overrideRoot = nil }
        for index in 0..<count {
            let folder = base.appendingPathComponent(String(index), isDirectory: true)
            FileLayout.overrideRoot = folder
            let script = try DeliveryCase.read(folder)
            let id = try String(contentsOf: folder.appendingPathComponent("id"), encoding: .utf8)
            let trace = "case \(index) \(script.cut), partial=\(script.partial), never=\(script.never), switched=\(script.switched)"
            let db = try HistoryStore.standard()
            let samples = Speech.samples(seconds: 1)
            let expected = samples.withUnsafeBytes { Data($0) }

            func check(_ snapshot: DeliveryCase.Snapshot) throws {
                let folders = try FileLayout.listSessionFolders(in: FileLayout.recordingsRoot)
                XCTAssertEqual(db.allIDsForTesting(), snapshot.index == nil ? [] : [id], trace)
                XCTAssertEqual(folders.count, snapshot.status == nil ? 0 : 1, trace)
                guard let session = folders.first else { return }
                let meta = try XCTUnwrap(SessionMeta.read(from: session), trace)
                XCTAssertNotEqual(meta.runID, SessionMeta.currentRunID, trace)
                XCTAssertEqual(meta.id.uuidString, id, trace)
                XCTAssertEqual(meta.status.rawValue, snapshot.status, trace)
                XCTAssertEqual(meta.cleanedTranscript, snapshot.text, trace)
                XCTAssertEqual(meta.rawTranscript, snapshot.text.map { $0 == "retry" ? "retry raw" : "raw" }, trace)
                XCTAssertEqual(meta.isPartial, snapshot.text != nil && script.partial, trace)
                let row = try XCTUnwrap(db.record(id: id), trace)
                XCTAssertEqual(row.status, snapshot.index, trace)
                if let only = snapshot.indexText {
                    XCTAssertEqual(row.rawTranscript, "raw", trace)
                    XCTAssertEqual(row.cleanedTranscript, only, trace)
                    XCTAssertEqual(row.isPartial, script.partial, trace)
                } else if snapshot.index == snapshot.status {
                    XCTAssertEqual(row.rawTranscript, meta.rawTranscript, trace)
                    XCTAssertEqual(row.cleanedTranscript, meta.cleanedTranscript, trace)
                    XCTAssertEqual(row.errorCode, meta.errorCode, trace)
                } else {
                    XCTAssertNil(row.rawTranscript, trace)
                    XCTAssertNil(row.cleanedTranscript, trace)
                }
                let audio = FileLayout.audioCAF(in: session)
                XCTAssertEqual(FileManager.default.fileExists(atPath: audio.path), snapshot.audio, trace)
                if snapshot.audio { XCTAssertTrue(try WAVEncoder.encode(cafURL: audio).dropFirst(44) == expected, trace) }
            }

            try check(script.before)
            if script.indexOnly {
                let path = try XCTUnwrap(db.record(id: id)).folder
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
            }
            let endpoint = ScriptedTranscription { url in
                guard try WAVEncoder.encode(cafURL: url).dropFirst(44) == expected else {
                    throw TranscriptionError.emptyTranscript
                }
                return TranscriptionResult(rawTranscript: "retry raw", cleanedTranscript: "retry", modelID: "retry",
                                           isPartial: script.partial)
            }
            for switched in [script.switched, !script.switched] {
                let provider: SettingsStore.TranscriptionProvider = switched ? .openAI : .gemini
                let scanner = RecoveryScanner(store: db, transcription: endpoint, audioRetentionDays: { script.retention },
                                              currentProvider: { provider })
                await scanner.scanAndRecover()
                try check(script.after)
                XCTAssertEqual(endpoint.callCount, script.calls, trace)
            }
            let queue = RetryQueue(store: db, transcription: endpoint, isOnline: { true },
                                   audioRetentionDays: { script.retention }, currentProvider: { .gemini })
            await queue.drain(trigger: .launch)
            try check(script.after)
            XCTAssertEqual(endpoint.callCount, script.calls, trace)
            XCTAssertEqual(db.records().map(\.id), script.after.status == nil ? [] : [id], trace)
            XCTAssertTrue(db.interruptedRecords().isEmpty, trace)
            XCTAssertTrue(db.retryableRecords().isEmpty, trace)
        }
    }
}
