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

final class SpeechScanVerificationTests: XCTestCase {
    func testEveryProbabilityPrefixAndTail() async {
        // FluidAudio 0.18.5 VadManager.chunkSize, checked 2026-12-26.
        // Sample values encode their positions so overlaps and omissions
        // remain observable even when two chunks have the same verdict.
        let chunk = 4096
        let input = (0..<(4 * chunk)).map { Float($0) / 16384 }
        let boundary: Float = 0.4
        let values = [boundary.nextDown, boundary, boundary.nextUp]
        var scripts = 1
        for count in 1...4 {
            scripts *= values.count
            for tail in [1, chunk - 1, chunk] {
                let samples = Array(input.prefix((count - 1) * chunk + tail))
                for script in 0..<scripts {
                    var digits = script
                    let answers = (0..<count).map { _ in
                        defer { digits /= values.count }
                        return values[digits % values.count]
                    }
                    var read = [Float]()
                    var calls = 0
                    let scan = await SileroSpeechDetector.scan(samples) { packet in
                        XCTAssertEqual(packet.count, calls == count - 1 ? tail : chunk)
                        read.append(contentsOf: packet)
                        guard calls < count else {
                            XCTFail("Read past the final packet")
                            return 1
                        }
                        defer { calls += 1 }
                        return answers[calls]
                    }
                    let hit = answers.firstIndex { $0 != values[0] }
                    let expected = hit.map { $0 + 1 } ?? count
                    XCTAssertEqual(calls, expected)
                    XCTAssertEqual(scan.chunksRead, expected)
                    XCTAssertEqual(scan.foundSpeech, hit != nil)
                    XCTAssertEqual(scan.loudest, answers.prefix(expected).max())
                    XCTAssertTrue(read.elementsEqual(samples.prefix(expected * chunk)))
                }
            }
        }
    }
}

private actor SpeechProbe: SpeechDetecting, TranscriptionEngine {
    let modelID = "script"
    let answersTheSameTwice: Bool
    private let expected: [Float]
    private let verdict: String
    private let answers: [String]
    private(set) var detections = 0
    private(set) var requests = 0

    init(samples: [Int16], verdict: String, first: String, second: String) {
        expected = samples.map { Float($0) / 32_768 }
        self.verdict = verdict
        answers = [first, second]
        answersTheSameTwice = second == "local"
    }

    func containsSpeech(cafURL: URL) async -> Bool? {
        detections += 1
        XCTAssertTrue(try GGUFEngine.samples(of: cafURL).elementsEqual(expected))
        return verdict == "unknown" ? nil : verdict == "yes"
    }

    func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        try await transcript(cafURL: cafURL, keywords: keywords, deadline: deadline).text
    }

    func transcript(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> EngineTranscript {
        XCTAssertTrue(try GGUFEngine.samples(of: cafURL).elementsEqual(expected))
        requests += 1
        guard requests <= answers.count else { throw TranscriptionError.badRequest("extra attempt") }
        switch answers[requests - 1] {
        case "valid": return EngineTranscript(text: "  words  ")
        case "partial": return EngineTranscript(text: "  words  ", isPartial: true)
        case "empty": return EngineTranscript(text: " \n ")
        case "foreign": return EngineTranscript(text: "না")
        case "offline": throw TranscriptionError.offline
        case "auth": throw TranscriptionError.auth
        default: throw TranscriptionError.badRequest("unexpected resend")
        }
    }
}

@MainActor
final class SpeechDecisionVerificationTests: RetryFixture {
    func testRollingFloorAndSessionPeak() {
        let low = AudioLevelCurve.dBFS(fromLevel: 0.01)
        let high = AudioLevelCurve.dBFS(fromLevel: 0.5)
        for mask in 0..<1024 {
            var meter = NoiseFloorEstimator(capacity: 8)
            for index in 0..<10 {
                meter.ingest(level: mask & (1 << index) == 0 ? 0.01 : 0.5)
                if index < 7 { XCTAssertNil(meter.measuredSNR) }
            }
            // Swift Int.nonzeroBitCount, checked 2026-12-26.
            let floor = (mask >> 2).nonzeroBitCount >= 7 ? high : low
            XCTAssertEqual(meter.floorDB, floor)
            XCTAssertEqual(meter.measuredSNR, (mask == 0 ? low : high) - floor)
        }
        var meter = NoiseFloorEstimator()
        for count in 1...1201 {
            meter.ingest(level: Float(count) / 2048)
            if count >= 8 {
                let n = min(count, 600)
                let position = count - n + 1 + (n + 4) / 10
                XCTAssertEqual(meter.floorDB, AudioLevelCurve.dBFS(fromLevel: Float(position) / 2048))
            }
        }
    }

    func testEveryFrameCountAtTheSecondChanceBoundary() async throws {
        for answer in [" ", "না"] {
            var missed = [Int]()
            for frames in 8000...9601 {
                do {
                    let heard = try await GeminiTranscriptionService.transcriptWithSecondChance(
                        durationSeconds: Double(frames) / 16_000,
                        primary: { @Sendable in EngineTranscript(text: answer) },
                        resend: { @Sendable in EngineTranscript(text: " words ", isPartial: true) },
                        isPlausible: { @Sendable text in text == "words" }
                    )
                    XCTAssertEqual(heard.text, "words")
                    XCTAssertTrue(heard.isPartial)
                } catch TranscriptionError.emptyTranscript {
                    missed.append(frames)
                }
            }
            if let first = missed.first, let last = missed.last {
                XCTFail("Primary '\(answer)' lost \(missed.count) second chances from \(first) to \(last) frames")
            }
        }
    }

    func testDetectedSpeechRemainsRetryable() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipIf(env["JOT_VERIFY"] != "1", "Run scripts/verify.sh for speech decisions")
        let rows = try XCTUnwrap(env["JOT_SPEECH_CASES"]).split(separator: "\n")
        XCTAssertEqual(rows.count, 44)
        try await replayAll(rows.map(String.init))
    }

    func testLeanBatchDecisions() async throws {
        let rows = try DictationProofCases.load().batch
        XCTAssertEqual(rows.count, 504)
        try await replayAll(rows)
    }

    private func replayAll(_ rows: [String]) async throws {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: "spokenLanguages")
        let entries = defaults.object(forKey: "dictionaryEntries")
        defer {
            defaults.set(saved, forKey: "spokenLanguages")
            defaults.set(entries, forKey: "dictionaryEntries")
        }
        defaults.removeObject(forKey: "dictionaryEntries")
        SettingsStore().setSpokenLanguages(SpokenLanguages(["en"]))
        for row in rows {
            try await replay(row)
        }
    }

    private func replay(_ trace: String) async throws {
        let fields = trace.split(separator: " ").map(String.init)
        XCTAssertEqual(fields.count, 8)
        let frames = try XCTUnwrap(Int(fields[0]))
        let magnitude = fields[1] == "loud" ? 2048 : 10
        let samples = (0..<frames).map { Int16(($0 % 97 < 48 ? 1 : -1) * magnitude) }
        let probe = SpeechProbe(samples: samples, verdict: fields[2], first: fields[3], second: fields[4])
        let service = SpeechGatedTranscriptionService(wrapping: EngineTranscriptionService(engine: probe),
                                                      detector: probe, enabled: { fields[2] != "off" })
        let fake = DictationCoordinatorTests.FakeCapture()
        fake.result = AudioCaptureResult(framesWritten: Int64(frames), durationSeconds: Double(frames) / 16_000,
                                         peakLevel: AudioLevelCurve.level(fromRMS: Float(magnitude) / 32_768))
        // Cross-check the summary against actual capture at both ends of
        // the suspect interval, and at the first successful resend.
        let useMic = [8000, 9599, 9600].contains(frames) && fields[1] == "loud" && fields[3] == "empty" && fields[4] == "valid"
        let microphones = ScriptedMicrophones([.speaking(samples)])
        let insert = DictationCoordinatorTests.FakeInserter()
        let c = DictationCoordinator(
            audioFactory: {
                if useMic { return AudioCaptureEngine(makeGraph: { microphones.next() }) }
                return fake
            }, transcription: service, insertion: insert, noiseHandlingEnabled: { false },
            currentProvider: { fields[4] == "local" ? .gguf : .openAI }, secureInputActive: { false }
        )
        let db = try XCTUnwrap(store)
        c.onSessionUpdate = { db.upsert(meta: $0, folder: $1) }
        var warnings: [DictationCoordinator.MissingWords] = []
        c.onWordsMissing = { warnings.append($0) }
        var discarded = false
        c.onSessionDiscard = { id in
            discarded = true
            db.delete(id: id.uuidString, removeFolder: false)
        }
        XCTAssertTrue(c.handle(.begin), trace)
        let folder = try XCTUnwrap(c.activeSessionFolder)
        let limit = Date().addingTimeInterval(6)
        while !(useMic ? microphones.finished : fake.started) && Date() < limit {
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(useMic ? microphones.finished : fake.started, trace)
        let audio = FileLayout.audioCAF(in: folder)
        if !useMic { try write(samples, to: audio) }
        c.handle(.finalize)
        while !c.state.isTerminal && Date() < limit { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(c.state.isTerminal, trace)
        let calls = await probe.requests
        let detections = await probe.detections
        let before = db.records()
        db.reindex()
        let rows = db.records()
        let file = FileManager.default.fileExists(atPath: audio.path)
        let observed = "\(trace), detections=\(detections), requests=\(calls), state=\(c.state), rows=\(rows.count), audio=\(file)"
        let outcome = fields[7]
        let kept = outcome != "discard"
        let delivers = outcome == "insert" || outcome == "partial"
        XCTAssertEqual(insert.allowedSubmit, delivers ? outcome == "insert" : nil, observed)
        XCTAssertEqual(warnings, outcome == "partial" ? [.modelStoppedEarly] : [], observed)
        XCTAssertEqual(rows.count, before.count, observed)
        if file {
            XCTAssertTrue(try GGUFEngine.samples(of: audio).elementsEqual(samples.map { Float($0) / 32_768 }), observed)
        }
        let correct = switch outcome {
        case "keep":
            c.state == .failed(.validation) && rows.first?.status == "failed"
                && rows.first?.errorCode == "empty" && db.retryableRecords().isEmpty
        case "auth":
            c.state == .failed(.auth) && rows.first?.status == "failed" && rows.first?.errorCode == "auth"
        case "queue":
            c.state == .done(.queuedForRetry) && rows.first?.errorCode == "offline"
        case "discard": c.state == .done(.silent)
        case "insert", "partial":
            c.state == .done(.inserted) && rows.first?.rawTranscript == "words"
                && rows.first?.isPartial == (outcome == "partial")
        default: false
        }
        XCTAssertTrue(correct && discarded == !kept && file == kept && rows.count == (kept ? 1 : 0)
                      && detections == Int(fields[5]) && calls == Int(fields[6])
                      && insert.insertedText == (delivers ? "words" : nil), observed)
        XCTAssertTrue(db.deleteAll(removeFolders: true))
    }

    // AVAudioFile forWriting and AVAudioPCMBuffer, Apple, checked 2026-12-26.
    private func write(_ samples: [Int16], to url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                                 channels: 1, interleaved: true))
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = buffer.frameCapacity
        let channel = try XCTUnwrap(buffer.int16ChannelData)
        channel[0].update(from: samples, count: samples.count)
        try file.write(from: buffer)
    }
}
