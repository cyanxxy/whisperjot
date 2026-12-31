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

// Server messages from Gemini Live transcription, Microsoft MAI-Transcribe-2-Streaming
// Realtime, and Grok Speech to Text (checked 2026-12-26). No socket is opened.
private enum StreamKind: CaseIterable, Sendable {
    case smart, verbatim, microsoft, grok

    var dialect: any LiveDialect {
        switch self {
        case .smart, .verbatim: return GeminiLiveDialect(setup: LiveSetup(smart: self == .smart))
        case .microsoft: return MicrosoftLiveDialect(deployment: "test")
        case .grok: return GrokLiveDialect()
        }
    }

    var handshake: [String] {
        switch self {
        case .smart, .verbatim: return [#"{"setupComplete":{}}"#]
        case .microsoft: return [#"{"type":"session.created"}"#, #"{"type":"session.updated"}"#]
        case .grok: return [#"{"type":"transcript.created"}"#]
        }
    }

    var preview: [String] {
        switch self {
        case .smart, .verbatim:
            return [#"{"serverContent":{"interimInputTranscription":{"text":"preview"}}}"#]
        case .microsoft:
            return [
                #"{"type":"conversation.item.input_audio_transcription.delta","delta":"first"}"#,
                #"{"type":"conversation.item.input_audio_transcription.intermediate","intermediate":" preview"}"#,
            ]
        case .grok: return [#"{"type":"transcript.partial","text":"preview","is_final":false}"#]
        }
    }

    var final: [String] {
        switch self {
        case .smart, .verbatim:
            return [
                #"{"serverContent":{"inputTranscription":{"text":"first"}}}"#,
                lastSegment,
                #"{"serverContent":{"turnComplete":true}}"#,
            ]
        case .microsoft:
            return [#"{"type":"conversation.item.input_audio_transcription.completed","transcript":"first last"}"#]
        case .grok: return [#"{"type":"transcript.done","text":"first last","duration":1}"#]
        }
    }

    var lastSegment: String {
        self == .smart
            ? #"{"serverContent":{"inputTranscription":{"text":"first last"}}}"#
            : #"{"serverContent":{"inputTranscription":{"text":"last"}}}"#
    }
}

private enum Reply: Sendable {
    case full, onlyPreview, sendFailure, failedEndAfterReply, receiveFailure, clear
    case explicitClear, malformedFinal, malformedAfterCompletion
    case lateTurn, lateGeneration, combinedTurn, combinedGeneration
}

private actor VerificationSocket: LiveTransport {
    let kind: StreamKind
    let reply: Reply
    private let (inbox, incoming) = AsyncStream<Data>.makeStream()
    private let (receipts, acknowledge) = AsyncStream<Void>.makeStream()
    private var published = 0
    private var received = 0
    private var ended = false
    private var lastSegment: Task<Bool, Never>?
    private(set) var pcm = Data()
    private(set) var order: [String] = []

    init(_ kind: StreamKind, _ reply: Reply) {
        self.kind = kind
        self.reply = reply
    }

    func connect() async throws {
        for frame in kind.handshake { publish(frame) }
    }

    nonisolated func close() {
        incoming.finish()
        acknowledge.finish()
    }

    private func publish(_ frame: String) {
        incoming.yield(Data(frame.utf8))
        published += 1
    }

    func receive() async throws -> Data {
        // A new receive means the actor has already processed the previous
        // frame. Hold the end send until that point to force the reply race.
        if ended && received == published { acknowledge.yield(()) }
        for await frame in inbox {
            received += 1
            return frame
        }
        throw CancellationError()
    }

    func send(_ data: Data) async throws {
        guard kind == .grok else { throw ProbeError.unexpectedFrame }
        try sendAudio(data)
    }

    func sendText(_ text: String) async throws {
        let data = Data(text.utf8)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProbeError.unexpectedFrame
        }
        let realtime = json["realtimeInput"] as? [String: Any]
        let type = json["type"] as? String
        if json["setup"] != nil || type == "session.update" {
            order.append("setup")
        } else if realtime?["activityStart"] != nil {
            order.append("start")
        } else if let audio = realtime?["audio"] as? [String: Any],
                  let encoded = audio["data"] as? String, let chunk = Data(base64Encoded: encoded) {
            try sendAudio(chunk)
        } else if type == "input_audio_buffer.append",
                  let encoded = json["audio"] as? String, let chunk = Data(base64Encoded: encoded) {
            try sendAudio(chunk)
        } else if realtime?["activityEnd"] != nil || type == "input_audio_buffer.commit" || type == "audio.done" {
            try await end()
        } else {
            throw ProbeError.unexpectedFrame
        }
    }

    private enum ProbeError: Error { case unexpectedFrame, refusedAudio, refusedEnd }

    private func sendAudio(_ data: Data) throws {
        if reply == .sendFailure && !pcm.isEmpty { throw ProbeError.refusedAudio }
        if pcm.isEmpty { for frame in kind.preview { publish(frame) } }
        order.append("audio")
        pcm.append(data)
    }

    private func end() async throws {
        order.append("end")
        ended = true
        switch reply {
        case .full, .failedEndAfterReply:
            for frame in kind.final { publish(frame) }
            if reply == .failedEndAfterReply {
                for await _ in receipts { break }
                throw ProbeError.refusedEnd
            }
        case .receiveFailure:
            incoming.finish()
        case .onlyPreview:
            switch kind {
            case .smart, .verbatim: publish(#"{"serverContent":{"turnComplete":true}}"#)
            case .microsoft: publish(#"{"type":"conversation.item.input_audio_transcription.completed","transcript":""}"#)
            case .grok: publish(#"{"type":"transcript.done","text":"","duration":1}"#)
            }
        case .clear:
            publish(#"{"serverContent":{"inputTranscription":{},"turnComplete":true}}"#)
        case .explicitClear:
            publish(#"{"server_content":{"input_transcription":{"text":""},"turn_complete":true}}"#)
        case .malformedFinal, .malformedAfterCompletion:
            publish(#"{"serverContent":{"inputTranscription":{"text":"prefix"}}}"#)
            if reply == .malformedAfterCompletion {
                publish(#"{"serverContent":{"generationComplete":true}}"#)
                publish(#"{"server_content":{"input_transcription":{"text":7}}}"#)
            } else {
                publish(#"{"serverContent":{"inputTranscription":{"text":7},"turnComplete":true}}"#)
            }
        case .lateTurn, .lateGeneration, .combinedTurn, .combinedGeneration:
            // Schedule both updates before the client can finish. Delivery
            // of the second segment is independent of the client's outcome.
            lastSegment = Task { [kind, incoming] in
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return false
                }
                if case .terminated = incoming.yield(Data(kind.lastSegment.utf8)) { return false }
                return true
            }
            let flag = reply == .lateTurn || reply == .combinedTurn ? "turnComplete" : "generationComplete"
            if reply == .combinedTurn || reply == .combinedGeneration {
                publish(#"{"serverContent":{"inputTranscription":{"text":"first"},"\#(flag)":true}}"#)
            } else {
                publish(#"{"serverContent":{"inputTranscription":{"text":"first"}}}"#)
                publish(#"{"serverContent":{"\#(flag)":true}}"#)
            }
        case .sendFailure:
            throw ProbeError.unexpectedFrame
        }
    }

    func lastSegmentAccepted() async -> Bool? {
        await lastSegment?.value
    }
}

@MainActor
final class LiveVerificationTests: RetryFixture {
    func testEverySampleValueSurvivesLocalStreamingConversion() throws {
        // Match the odd-stride permutation in FlacEncoderTests. Check the
        // intermediate samples as well as the bytes returned by pcmBytes.
        let samples = (0...65_536).map { Int16(truncatingIfNeeded: $0 * 257) }
        for size in [1, 1600, 4095, 4096, 4097] {
            for start in stride(from: 0, to: samples.count, by: size) {
                let part = samples[start..<min(start + size, samples.count)]
                let wire = part.withUnsafeBytes { Data($0) }
                let buffer = try XCTUnwrap(ParakeetLiveTranscriber.buffer(from: wire))
                XCTAssertEqual(Int(buffer.frameLength), part.count)
                let channel = try XCTUnwrap(buffer.int16ChannelData)
                let actual = UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength))
                XCTAssertTrue(actual.elementsEqual(part), "sample offset \(start), packet size \(size)")
                XCTAssertEqual(AudioCaptureEngine.pcmBytes(from: buffer), wire)
            }
        }
    }

    func testGeminiFrameFieldsRemainIndependent() throws {
        // Nil omits the whole field. An empty object represents an unset
        // text field, which has special meaning for SMART voice editing.
        let inputs: [[String: String]?] = [nil, [:], ["text": ""], ["text": "words"]]
        let interims: [[String: String]?] = [nil, [:], ["text": "preview"]]
        for smart in [false, true] {
            for snake in [false, true] {
                for input in inputs {
                    for interim in interims {
                        for flags in 0..<4 {
                            for warning in 0..<3 {
                                try checkFrame(smart: smart, snake: snake, input: input, interim: interim,
                                               flags: flags, warning: warning)
                            }
                        }
                    }
                }
            }
        }
    }

    private func checkFrame(
        smart: Bool, snake: Bool, input: [String: String]?, interim: [String: String]?, flags: Int, warning: Int
    ) throws {
        var content: [String: Any] = [:]
        if let input { content[snake ? "input_transcription" : "inputTranscription"] = input }
        if let interim { content[snake ? "interim_input_transcription" : "interimInputTranscription"] = interim }
        content[snake ? "turn_complete" : "turnComplete"] = flags & 1 != 0
        content[snake ? "generation_complete" : "generationComplete"] = flags & 2 != 0
        let goAway = snake ? "go_away" : "goAway"
        if warning == 1 { content[goAway] = [String: String]() }
        var root: [String: Any] = [snake ? "server_content" : "serverContent": content]
        if warning == 2 { root[goAway] = [String: String]() }
        let data = try JSONSerialization.data(withJSONObject: root)
        var expected: [LiveEvent] = []
        if input?["text"] == "words" { expected.append(.final("words")) }
        else if smart && input != nil { expected.append(.final("")) }
        if interim?["text"] != nil { expected.append(.partial("preview")) }
        if flags != 0 { expected.append(.turnComplete) }
        if warning != 0 { expected.append(.goAway) }
        XCTAssertEqual(LiveProtocol.decode(data, smart: smart), expected, "smart=\(smart), \(root)")
    }

    func testEveryDialectRequiresCompleteAudioAndACommittedTurn() async throws {
        for kind in StreamKind.allCases {
            for reply in [Reply.full, .onlyPreview, .sendFailure, .failedEndAfterReply, .receiveFailure] {
                for delta: Int64 in [-1, 0, 1] {
                    try await check(kind, reply, delta: delta)
                }
            }
        }
        for delta: Int64 in [-1, 0, 1] { try await check(.smart, .clear, delta: delta) }
    }

    private func check(_ kind: StreamKind, _ reply: Reply, delta: Int64) async throws {
        let trace = "\(kind), \(reply), frame delta \(delta)"
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let socket = VerificationSocket(kind, reply)
        let session = LiveTranscriptionSession(transport: socket, dialect: kind.dialect)
        let stats = LiveStats(defaults: defaults)
        let live = LiveTranscriber(session: session, modelID: "test", replacementRules: { [] }, stats: stats)
        let packets = [Data([1, 2]), Data([3, 4, 5, 6]), Data([7, 8])]
        live.enqueue(packets[0])
        try await live.begin()
        live.enqueue(packets[1])
        live.enqueue(packets[2])
        let result = await live.finish(deadline: 2, framesWritten: 4 + delta)
        let expected = delta != 0 ? nil : reply == .full ? "first last" : reply == .clear ? "" : nil
        XCTAssertEqual(result?.rawTranscript, expected, trace)
        XCTAssertEqual(result?.cleanedTranscript, expected, trace)
        XCTAssertEqual(stats.attempts, 1, trace)
        XCTAssertEqual(stats.successes, expected == nil ? 0 : 1, trace)
        let pcm = await socket.pcm
        let order = await socket.order
        let prefix: [String] = switch kind {
        case .smart, .verbatim: ["setup", "start"]
        case .microsoft: ["setup"]
        case .grok: []
        }
        let sent = reply == .sendFailure ? packets[0] : packets.reduce(Data(), +)
        let accepted = await session.acceptedBytes
        XCTAssertEqual(accepted, Int64(sent.count), trace)
        XCTAssertEqual(pcm, sent, trace)
        XCTAssertEqual(order, prefix + (reply == .sendFailure ? ["audio"] : ["audio", "audio", "audio", "end"]), trace)
    }
}

extension LiveVerificationTests {
    func testLiveOrBatchOwnsTheWholeRecording() async throws {
        for kind in StreamKind.allCases {
            for reply in [Reply.full, .onlyPreview, .sendFailure, .failedEndAfterReply, .receiveFailure] {
                try await dictate(kind, reply)
            }
        }
        try await dictate(.smart, .clear)
        try await dictate(.smart, .explicitClear)
    }

    func testMalformedGeminiFinalUsesTheWholeBatchRecordingOnce() async throws {
        for kind in [StreamKind.smart, .verbatim] {
            try await dictate(kind, .malformedFinal)
            try await dictate(kind, .malformedAfterCompletion)
        }
    }

    // The Gemini Live transcription guide waits for either completion flag.
    // The generic Live reference leaves input ordering unspecified (2026-12-26).
    // Test the weaker contract separately, without attributing it to a real server.
    func testCompletionBeforeTheLastInputTranscript() async throws {
        for kind in [StreamKind.smart, .verbatim] {
            for reply in [Reply.lateTurn, .lateGeneration, .combinedTurn, .combinedGeneration] {
                try await dictate(kind, reply)
            }
        }
    }

    private func dictate(_ kind: StreamKind, _ reply: Reply) async throws {
        let trace = "\(kind), \(reply)"
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let socket = VerificationSocket(kind, reply)
        let session = LiveTranscriptionSession(transport: socket, dialect: kind.dialect)
        let live = LiveTranscriber(session: session, modelID: "live", replacementRules: { [] },
                                   stats: LiveStats(defaults: defaults))
        let samples = Speech.samples(seconds: 1)
        let microphones = ScriptedMicrophones([.speaking(samples)])
        let expectedSamples = samples.map { Float($0) / 32_768 }
        let batch = ScriptedTranscription { url in
            let captured = try GGUFEngine.samples(of: url)
            XCTAssertTrue(captured.elementsEqual(expectedSamples), "Incomplete batch input in \(trace)")
            return TranscriptionResult(rawTranscript: "batch", cleanedTranscript: "batch", modelID: "batch")
        }
        let provider: SettingsStore.TranscriptionProvider = switch kind {
        case .smart, .verbatim: .gemini
        case .microsoft: .microsoft
        case .grok: .xai
        }
        let inserter = DictationCoordinatorTests.FakeInserter()
        let c = DictationCoordinator(
            audioFactory: { AudioCaptureEngine(makeGraph: { microphones.next() }) },
            transcription: batch, insertion: inserter, noiseHandlingEnabled: { false },
            currentProvider: { provider }, couldHaveBeenSaid: { _ in true }, secureInputActive: { false },
            makeLiveSession: { selected, _ in
                XCTAssertEqual(selected.provider, provider, trace)
                return live
            }
        )
        let db = try XCTUnwrap(store)
        c.onSessionUpdate = { db.upsert(meta: $0, folder: $1) }
        var insertions = 0
        inserter.during = { insertions += 1 }
        XCTAssertTrue(c.handle(.begin), trace)
        let folder = try XCTUnwrap(c.activeSessionFolder)
        let deadline = Date().addingTimeInterval(12)
        while !microphones.finished || !c.partialTranscript.contains("preview") {
            guard Date() < deadline, !c.state.isTerminal else {
                c.handle(.cancel)
                await c.prepareForTermination()
                return XCTFail("No live preview in \(trace)")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        c.handle(.finalize)
        while !c.state.isTerminal && Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(c.state.isTerminal, trace)
        let stored = try XCTUnwrap(SessionMeta.read(from: folder))
        let row = try XCTUnwrap(db.records().first)
        let expectedPCM = samples.withUnsafeBytes { Data($0) }
        let sent = await socket.pcm
        if reply == .sendFailure {
            XCTAssertTrue(!sent.isEmpty && sent.count < expectedPCM.count && expectedPCM.starts(with: sent), trace)
        } else {
            XCTAssertEqual(sent, expectedPCM, trace)
        }
        let disk = try GGUFEngine.samples(of: FileLayout.audioCAF(in: folder))
        XCTAssertTrue(disk.elementsEqual(expectedSamples), "Disk audio differs in \(trace)")
        XCTAssertEqual(stored.provider, provider.rawValue, trace)
        XCTAssertEqual(stored.rawTranscript, row.rawTranscript, trace)
        XCTAssertEqual(stored.cleanedTranscript, inserter.insertedText, trace)
        XCTAssertEqual(c.lastResult, inserter.insertedText, trace)
        XCTAssertEqual(insertions, reply == .clear || reply == .explicitClear ? 0 : 1, trace)
        switch reply {
        case .full:
            XCTAssertEqual(inserter.insertedText, "first last", trace)
            XCTAssertEqual(batch.callCount, 0, trace)
        case .clear, .explicitClear:
            XCTAssertEqual(stored.errorCode, "voiceEditCleared", trace)
            XCTAssertNil(inserter.insertedText, trace)
            XCTAssertEqual(batch.callCount, 0, trace)
        case .lateTurn, .lateGeneration, .combinedTurn, .combinedGeneration:
            let delivery = await socket.lastSegmentAccepted()
            let accepted = try XCTUnwrap(delivery)
            let safe = inserter.insertedText == "first last" || (inserter.insertedText == "batch" && batch.callCount == 1)
            XCTAssertTrue(safe, "\(trace), later segment accepted=\(accepted), inserted=\(inserter.insertedText ?? "none"), history=\(row.displayText), batch=\(batch.callCount)")
        default:
            XCTAssertEqual(stored.rawTranscript, "batch", trace)
            XCTAssertEqual(inserter.insertedText, "batch", trace)
            XCTAssertEqual(batch.calls, [folder.lastPathComponent], trace)
        }
        XCTAssertTrue(db.deleteAll(removeFolders: true))
    }
}
