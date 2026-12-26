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

private typealias Vendor = SettingsStore.TranscriptionProvider

// The normal vendor clients construct their HTTP transport internally.
// Supply the existing test-only URLProtocol hook and an inert URL while
// retaining the actual HTTP handling, decoders, service and retry policy.
private struct BufferedReplyEngine: TranscriptionEngine {
    let provider: Vendor
    let http = EngineHTTP(auth: { [:] }, protocolClasses: [ScriptedReplies.self])
    var modelID: String { "fixture" }

    func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        guard let url = URL(string: "https://fixture.invalid/transcribe") else { throw URLError(.badURL) }
        let audio = try WAVEncoder.encode(cafURL: cafURL)
        let data = try await http.post(url, body: audio, contentType: "audio/wav", deadline: deadline,
                                       label: "fixture", error: error)
        return try decode(data)
    }

    func error(_ status: Int, _ data: Data) -> TranscriptionError {
        switch provider {
        case .microsoft: return Microsoft.httpError(status: status, data: data)
        case .openAI: return OpenAI.httpError(status: status, data: data)
        case .xai: return Grok.httpError(status: status, data: data)
        case .elevenLabs: return ElevenLabs.httpError(status: status, data: data)
        case .meta: return MetaClient.httpError(status: status, data: data, model: modelID)
        case .openRouter: return OpenRouter.httpError(status: status, data: data, model: modelID)
        default: preconditionFailure("unscripted provider")
        }
    }

    // One JSON text per buffered response (RFC 8259 section 2). Azure
    // transcription 2025-10-15 ChannelCombinedPhrases, reviewed 2026-12-26.
    func decode(_ data: Data) throws -> String {
        switch provider {
        case .microsoft: return try Microsoft.extractText(from: data)
        case .openAI: return try OpenAI.extractText(from: data)
        case .xai: return try Grok.extractText(from: data)
        case .elevenLabs: return try ElevenLabs.extractText(from: data)
        case .meta: return try MetaClient.extractTranscript(from: data)
        case .openRouter: return try OpenRouter.extractText(from: data)
        default: preconditionFailure("unscripted provider")
        }
    }
}

@MainActor
final class VendorReplyVerificationTests: RetryFixture {
    private func rows(_ file: String) throws -> [[String]] {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["JOT_VERIFY"] == "1")
        let path = URL(fileURLWithPath: try XCTUnwrap(env["JOT_VENDOR_CASES"])).appendingPathComponent(file)
        return try String(contentsOf: path, encoding: .utf8).split(separator: "\n").map {
            $0.split(separator: "\t").map(String.init)
        }
    }

    private func bytes(_ encoded: String) throws -> Data {
        if encoded == "-" { return Data() }
        return try XCTUnwrap(Data(base64Encoded: encoded))
    }

    func testValidResponses() throws { try check("valid", size: 108) }
    func testIncompleteResponses() throws { try check("cut", size: 124) }
    func testRequiredFields() throws { try check("shape", size: 66) }
    func testPhraseArrays() throws { try check("phrases", size: 400) }
    func testBufferedMessageEndsAfterTheResponse() throws { try check("tail", size: 36) }
    func testFailureClasses() throws { try check("status", size: 2400) }

    private func check(_ group: String, size: Int) throws {
        let samples = try rows("parse.tsv").filter { $0[1] == group }
        XCTAssertEqual(samples.count, size)
        var engines = [Vendor: BufferedReplyEngine]()
        var errors = [String]()
        var missing = 0, words = 0
        for row in samples {
            let provider = try XCTUnwrap(Vendor(rawValue: row[0]))
            if engines[provider] == nil { engines[provider] = BufferedReplyEngine(provider: provider) }
            let engine = try XCTUnwrap(engines[provider])
            let status = try XCTUnwrap(Int(row[2]))
            let data = try bytes(row[3])
            let expected = try bytes(row[5])
            let kind: String
            let text: String
            do {
                if status != 200 { throw engine.error(status, data) }
                text = try engine.decode(data)
                kind = "ok"
            } catch let error as TranscriptionError {
                kind = error.errorCode
                text = ""
            }
            if kind != row[4] || !text.utf8.elementsEqual(expected) {
                if kind == "ok" {
                    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { missing += 1 }
                    else { words += 1 }
                }
                errors.append("\(row[0]) \(status) \(row[4])->\(kind)")
            }
        }
        XCTAssertTrue(errors.isEmpty, "parse \(group) \(errors.count)/\(size), empty=\(missing), words=\(words). \(errors.prefix(5))")
    }

    func testOrdinaryServiceDecisions() async throws { try await sessions("controls", size: 48) }
    func testMediaErrorsKeepTheRecording() async throws { try await sessions("media", size: 12) }
    func testIncompletePhrasesCannotReachTheCursor() async throws { try await sessions("phrases", size: 16) }
    func testExtraContentCannotReachTheCursor() async throws { try await sessions("tail", size: 12) }

    private func sessions(_ group: String, size: Int) async throws {
        let scripts = try rows("sessions.tsv").filter { $0[5] == group }
        XCTAssertEqual(scripts.count, size)
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: "spokenLanguages")
        let entries = defaults.object(forKey: "dictionaryEntries")
        defer {
            defaults.set(saved, forKey: "spokenLanguages")
            defaults.set(entries, forKey: "dictionaryEntries")
        }
        defaults.removeObject(forKey: "dictionaryEntries")
        defaults.removeObject(forKey: "spokenLanguages")
        var errors = [String]()
        for row in scripts {
            if let error = try await replay(row) { errors.append(error) }
        }
        XCTAssertTrue(errors.isEmpty, "sessions \(group) \(errors.count)/\(size). \(errors.joined(separator: " | "))")
    }

    private func write(_ frames: Int, to url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                                 channels: 1, interleaved: true))
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = buffer.frameCapacity
        let data = try XCTUnwrap(buffer.int16ChannelData?[0])
        for i in 0..<frames { data[i] = i % 80 < 40 ? 6000 : -6000 }
        try file.write(from: buffer)
    }

    private func replay(_ row: [String]) async throws -> String? {
        let provider = try XCTUnwrap(Vendor(rawValue: row[0]))
        let frames = try XCTUnwrap(Int(row[2]))
        let replies: [ScriptedReplies.Reply] = try row[3].split(separator: ",").map { part in
            let pair = part.split(separator: ":")
            return (try XCTUnwrap(Int(pair[0])), [:], String(decoding: try bytes(String(pair[1])), as: UTF8.self))
        }
        // Keep the response stable across an unexpected extra send.
        let last = try XCTUnwrap(replies.last)
        ScriptedReplies.load(replies + Array(repeating: last, count: row[5] == "media" ? 16 : 1))
        let service = EngineTranscriptionService(engine: BufferedReplyEngine(provider: provider))
        let capture = DictationCoordinatorTests.FakeCapture()
        capture.result = AudioCaptureResult(framesWritten: Int64(frames), durationSeconds: Double(frames) / 16_000, peakLevel: 1)
        let insert = DictationCoordinatorTests.FakeInserter()
        let c = DictationCoordinator(audioFactory: { capture }, transcription: service, insertion: insert,
                                     noiseHandlingEnabled: { false }, currentProvider: { provider }, secureInputActive: { false })
        let db = try XCTUnwrap(store)
        c.onSessionUpdate = { meta, folder in
            db.upsert(meta: meta, folder: folder)
            RetentionPolicy.purgeAudioIfNeverKeep(meta: meta, folder: folder, audioRetentionDays: -1)
        }
        c.onSessionDiscard = { id in db.delete(id: id.uuidString, removeFolder: false) }
        XCTAssertTrue(c.handle(.begin))
        let folder = try XCTUnwrap(c.activeSessionFolder)
        let audio = FileLayout.audioCAF(in: folder)
        let limit = Date().addingTimeInterval(6)
        while !capture.started && Date() < limit { await Task.yield() }
        XCTAssertTrue(capture.started)
        try write(frames, to: audio)
        c.handle(.finalize)
        while !c.state.isTerminal && Date() < limit { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(c.state.isTerminal)
        db.reindex()
        let rows = db.records()
        let current = rows.first
        let kept = FileManager.default.fileExists(atPath: audio.path)
        let correct = row[4] == "insert"
            ? current?.status == "inserted" && current?.rawTranscript == "complete words"
                && current?.displayText == "complete words" && current?.isPartial == false
                && insert.insertedText == "complete words" && !kept
            : current?.status == "failed" && current?.rawTranscript == nil && current?.errorCode == row[4]
                && insert.insertedText == nil && kept
        let initial = ScriptedReplies.served
        if row[5] == "media" {
            let queue = RetryQueue(store: db, transcription: service, isOnline: { true },
                                   audioRetentionDays: { -1 }, currentProvider: { provider })
            for _ in 0..<7 { await queue.drain(trigger: .networkRestored) }
            XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        }
        let served = ScriptedReplies.served
        XCTAssertTrue(db.deleteAll(removeFolders: true))
        if correct && served == replies.count && rows.count == 1 { return nil }
        return "\(row[0]) \(row[1]) \(frames) calls=\(initial)->\(served) text=\(insert.insertedText ?? "-") row=\(current?.status ?? "-")/\(current?.errorCode ?? "-") audio=\(kept)"
    }
}
