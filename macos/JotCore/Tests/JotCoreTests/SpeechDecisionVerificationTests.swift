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

/// Hold the one shared load open across independent dictations. Zero
/// expires only the first wait. The loader itself has no timer.
@MainActor
private final class ColdModel {
    let release = BoundedResult<Void>()
    var loads = 0
    var waits = 0
    var expireFirst = false
    var fails = false

    func load(_ url: URL) async throws -> SileroSpeechDetector.Analyze {
        loads += 1
        await release.wait()
        try Task.checkCancellation()
        if fails { throw CocoaError(.fileReadCorruptFile) }
        return { samples in await SileroSpeechDetector.scan(samples) { _ in 0.1 } }
    }

    func wait(_ load: SileroSpeechDetector.Load) async -> SileroSpeechDetector.Analyze? {
        waits += 1
        return await SileroSpeechDetector.waitForLoad(load, seconds: expireFirst && waits == 1 ? 0 : 30)
    }
}

@MainActor
final class SpeechDecisionVerificationTests: RetryFixture {
    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw CancellationError() }
            await Task.yield()
        }
    }

    private func detector(
        _ model: ColdModel, read: @escaping SileroSpeechDetector.Reader = CaptureSamples.read
    ) throws -> SileroSpeechDetector {
        let models = root.appendingPathComponent("models")
        let bundle = models.appendingPathComponent("silero-vad-unified-256ms-v6.2.1.mlmodelc")
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("weights"), withIntermediateDirectories: true)
        try Data([1]).write(to: bundle.appendingPathComponent("coremldata.bin"))
        try Data(#"program(1.0) { "@model_path/weights/weight.bin" }"#.utf8).write(to: bundle.appendingPathComponent("model.mil"))
        try Data([1]).write(to: bundle.appendingPathComponent("weights/weight.bin"))
        return SileroSpeechDetector(modelDirectory: models, read: read, load: model.load, wait: model.wait)
    }

    func testColdWaitCannotOutliveItsDeadlineOrCancelTheSharedLoader() async throws {
        let url = root.appendingPathComponent("quiet.caf")
        try write([Int16](repeating: 0, count: 16_000), to: url)
        for outcome in ["success", "failure", "expire", "cancel"] {
            let model = ColdModel()
            defer { Task { await model.release.resolve(()) } }
            model.fails = outcome == "failure"
            model.expireFirst = outcome == "expire"
            let gate = try detector(model)
            await gate.prepare()
            var finished = false
            let first = Task {
                defer { finished = true }
                return await gate.containsSpeech(cafURL: url)
            }
            try await waitFor { model.waits == 1 && model.loads == 1 }
            let second = Task { await gate.containsSpeech(cafURL: url) }
            try await waitFor { model.waits == 2 }
            let abandoned = outcome == "expire" || outcome == "cancel"
            if outcome == "cancel" { first.cancel() }
            if abandoned { try await waitFor { finished } }
            await model.release.resolve(())
            let a = await first.value, b = await second.value
            let cached = await gate.containsSpeech(cafURL: url)
            XCTAssertEqual(a, model.fails || abandoned ? nil : false, outcome)
            XCTAssertEqual(b, model.fails ? nil : false, outcome)
            XCTAssertEqual(cached, b, outcome)
            XCTAssertEqual(model.loads, 1, outcome)
            XCTAssertEqual(model.waits, 2, outcome)
        }
    }

    func testOnlyCompleteCaptureFilesCanAuthorizeSilence() async throws {
        let model = ColdModel()
        await model.release.resolve(())
        let url = root.appendingPathComponent("recording.caf")
        let gate = try detector(model)
        for (rate, channels, frames) in [(16_000, 1, 0), (24_000, 1, 64), (16_000, 2, 64)] {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Double(rate),
                                                     channels: AVAudioChannelCount(channels)))
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            if frames > 0 {
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
                buffer.frameLength = buffer.frameCapacity
                let samples = try XCTUnwrap(buffer.floatChannelData)
                for index in 0..<channels { samples[index].update(repeating: 0, count: frames) }
                try file.write(from: buffer)
            }
            file.close()
            let verdict = await gate.containsSpeech(cafURL: url)
            XCTAssertNil(verdict)
        }
        let failed = try detector(model) { _, accept in
            try [Float](repeating: 0, count: 16_000).withUnsafeBufferPointer(accept)
            throw CocoaError(.fileReadUnknown)
        }
        let result = await failed.containsSpeech(cafURL: url)
        XCTAssertNil(result)
        // Truncate after the first real block so AVAudioFile already
        // knows the full length (FileHandle.truncate, Apple, 2026-12-31).
        try write([Int16](repeating: 0, count: 16_000 * 60), to: url)
        let truncated = try detector(model) { source, accept in
            var first = true
            try CaptureSamples.read(source) { samples in
                try accept(samples)
                if first {
                    first = false
                    let handle = try FileHandle(forWritingTo: source)
                    try handle.truncate(atOffset: 32_000)
                    try handle.close()
                }
            }
        }
        let afterTruncation = await truncated.containsSpeech(cafURL: url)
        XCTAssertNil(afterTruncation)
        XCTAssertEqual(try Data(contentsOf: url).count, 32_000)
    }

    func testColdGateThroughBatchAndLiveDelivery() async throws {
        for liveMode in [false, true] {
            for outcome in ["expire", "cancel", "negative"] {
                let model = ColdModel()
                defer { Task { await model.release.resolve(()) } }
                model.expireFirst = outcome == "expire"
                let gate = try detector(model)
                let live = LiveFallbackTests.ScriptedLive(outcome: .init(
                    rawTranscript: "live", cleanedTranscript: "live", modelID: "fixture"
                ))
                let batch = ScriptedTranscription()
                let gated = SpeechGatedTranscriptionService(wrapping: batch, detector: gate, enabled: { true })
                let capture = DictationCoordinatorTests.FakeCapture()
                capture.result = .init(framesWritten: 16_000, durationSeconds: 1, peakLevel: 1)
                let insert = DictationCoordinatorTests.FakeInserter()
                var deliveries = 0
                insert.during = { deliveries += 1 }
                let c = DictationCoordinator(
                    audioFactory: { capture }, transcription: gated, insertion: insert,
                    noiseHandlingEnabled: { false }, currentProvider: { .openAI }, secureInputActive: { false },
                    makeLiveSession: { _, _ in liveMode ? live : nil },
                    shouldDiscardAsNoSpeech: { await gate.containsSpeech(cafURL: $0) == false }
                )
                let history = try XCTUnwrap(store)
                c.onSessionUpdate = { history.upsert(meta: $0, folder: $1) }
                c.onSessionDiscard = { _ = history.delete(id: $0.uuidString, removeFolder: false) }
                XCTAssertTrue(c.handle(.begin))
                try await waitFor { capture.started }
                let folder = try XCTUnwrap(c.activeSessionFolder)
                try write([Int16](repeating: 2000, count: 16_000), to: FileLayout.audioCAF(in: folder))
                c.handle(.finalize)
                try await waitFor { model.waits == 1 }
                if outcome == "cancel" { c.handle(.cancel) }
                if outcome == "negative" { await model.release.resolve(()) }
                try await waitFor { c.state.isTerminal }
                await model.release.resolve(())
                let control = root.appendingPathComponent("control.caf")
                try write([Int16](repeating: 0, count: 16_000), to: control)
                let reused = await gate.containsSpeech(cafURL: control)
                XCTAssertEqual(reused, false)
                XCTAssertEqual(model.loads, 1)
                await c.prepareForTermination()
                history.reindex()
                let delivered = outcome == "expire"
                let words = delivered ? (liveMode ? "live" : "Hello.") : nil
                XCTAssertEqual(c.state, delivered ? .done(.inserted) : outcome == "cancel" ? .cancelled : .done(.silent))
                XCTAssertEqual(batch.callCount, delivered && !liveMode ? 1 : 0)
                XCTAssertEqual(deliveries, delivered ? 1 : 0)
                XCTAssertEqual(insert.insertedText, words)
                // The separate disputed-speech policy owns retention when
                // Live supplied words and a complete scan vetoed them.
                let rows = history.records()
                if outcome == "negative" && liveMode {
                    XCTAssertTrue(rows.allSatisfy { $0.rawTranscript == nil && $0.cleanedTranscript == nil })
                } else {
                    XCTAssertEqual(rows.map(\.displayText), [words].compactMap { $0 })
                }
                XCTAssertTrue(history.deleteAll(removeFolders: true))
            }
        }
    }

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
