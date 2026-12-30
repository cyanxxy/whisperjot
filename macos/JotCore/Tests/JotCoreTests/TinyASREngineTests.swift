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

final class TinyASREngineTests: XCTestCase {
    func testOnlyVersionTenCanOpenAPack() {
        for version in UInt32(9)...11 {
            XCTAssertEqual(TinyASRRuntime.supports(version: version), version == 10)
        }
        #if JOT_TINYASR
        XCTAssertTrue(TinyASRRuntime.isAvailable)
        #else
        XCTAssertFalse(TinyASRRuntime.isAvailable)
        #endif
    }

    func testNoSelectionCannotReadTheRecordingOrTriggerAnotherRun() async throws {
        let engine = TinyASREngine(selection: nil)
        XCTAssertTrue(engine.answersTheSameTwice)
        XCTAssertTrue(engine.handlesRequestRetries)
        do {
            _ = try await engine.transcribe(cafURL: URL(fileURLWithPath: "/dev/null"), keywords: [], deadline: 30)
            XCTFail("No language selected")
        } catch let error as TranscriptionError {
            guard case .modelUnavailable = error else { return XCTFail("Expected model unavailable, got \(error)") }
        }
    }

    func testLanguageStaysWithTheRequest() throws {
        let english = try XCTUnwrap(TinyASRSelection(packID: "en-ru-uk", language: "en"))
        let persian = try XCTUnwrap(TinyASRSelection(packID: "fa", language: "fa"))
        var context = DictationContext()
        context.provider = .tinyASR
        context.tinyASRSelection = english
        let engine = TinyASREngine(selection: nil)
        let bound = engine.forRequest(context: context)
        context.tinyASRSelection = persian
        XCTAssertEqual(bound.modelID, "tinyasr/en-ru-uk/en")
        XCTAssertEqual(engine.forRequest(context: context).modelID, "tinyasr/fa/fa")
    }

    func testDrainsEveryBlockAndTheUnpaddedTailBeforeFinalDrain() throws {
        var samples = [Int16](repeating: 0, count: 16_001)
        samples[0] = .min
        samples[16_000] = .max
        let url = try recording(samples)
        var calls = [String]()
        var sent = [Float]()
        var pieces: [String?] = [
            #"[{"text":"你"}]"#, nil, nil, "[]",
            #"[{"text":"好","join":true}]"#, #"[{"text":"world"},{"text":"!","join":true}]"#, nil,
        ]
        let result = try TinyASRFile.decode(cafURL: url, expired: { false }, push: { block in
            calls.append("push \(block.count)")
            sent.append(contentsOf: block)
        }, finish: { calls.append("finish") }, next: {
            calls.append("next")
            guard !pieces.isEmpty else { XCTFail("Read past EOF"); return nil }
            return pieces.removeFirst().map { Data($0.utf8) }
        })
        XCTAssertEqual(calls, ["push 16000", "next", "next", "push 1", "next", "finish", "next", "next", "next", "next"])
        XCTAssertTrue(sent.elementsEqual(samples.map { Float($0) / 32_768 }))
        XCTAssertEqual(result, EngineTranscript(text: "你好 world!"))
    }

    func testBrokenPiecesNeverBecomeSilenceOrCompleteText() throws {
        let url = try recording([1, 0])
        let invalid = ["[", "{}", "[1]", "[{}]", #"[{"text":1}]"#, #"[{"text":"a","join":0}]"#,
                       #"[{"text":"a","join":null}]"#, #"[{"text":"incomplete"},{}]"#]
        for piece in invalid.map({ Data($0.utf8) }) + [Data([0xff])] {
            XCTAssertThrowsError(try TinyASRFile.decode(
                cafURL: url, expired: { false }, push: { _ in }, finish: { XCTFail("Invalid piece") }, next: { piece }
            )) { error in
                guard case TranscriptionError.localModel = error else { return XCTFail("Expected local failure") }
            }
            var replies = [Data(#"[{"text":"first"}]"#.utf8), piece]
            let result = try TinyASRFile.decode(
                cafURL: url, expired: { false }, push: { _ in }, finish: { XCTFail("Invalid piece") },
                next: { replies.isEmpty ? nil : replies.removeFirst() }
            )
            XCTAssertEqual(result, EngineTranscript(text: "first", isPartial: true))
        }
    }

    func testExpiryKeepsOnlyWordsReceivedBeforeTheDeadline() throws {
        let url = try recording([1])
        var expired = true
        XCTAssertThrowsError(try TinyASRFile.decode(
            cafURL: url, expired: { expired }, push: { _ in XCTFail() }, finish: { XCTFail() }, next: { nil }
        )) { XCTAssertEqual($0 as? TranscriptionError, TinyASRFile.timedOut) }
        expired = false
        var calls = 0
        let result = try TinyASRFile.decode(
            cafURL: url, expired: { expired }, push: { _ in }, finish: { XCTFail() },
            next: {
                calls += 1
                expired = calls == 2
                return Data(#"[{"text":"word"}]"#.utf8)
            }
        )
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(result, EngineTranscript(text: "word", isPartial: true))
    }

    func testCancellationDuringFinalDrainDiscardsEvenAValidPrefix() async throws {
        let url = try recording([1])
        let decode = Task {
            var calls = 0
            return try TinyASRFile.decode(cafURL: url, expired: { false }, push: { _ in }, finish: {}, next: {
                calls += 1
                if calls == 2 { return nil }
                if calls == 3 { withUnsafeCurrentTask { $0?.cancel() } }
                return Data(#"[{"text":"word"}]"#.utf8)
            })
        }
        do {
            _ = try await decode.value
            XCTFail("A cancelled decode delivered text")
        } catch is CancellationError {
            XCTAssertTrue(decode.isCancelled)
        }
    }

    // AVAudioFile.write(from:), checked 2026-12-30. Include the last
    // incomplete frame, which is exactly where the file API needs finish.
    private func recording(_ samples: [Int16]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).caf")
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                                 channels: 1, interleaved: true))
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = buffer.frameCapacity
        try XCTUnwrap(buffer.int16ChannelData)[0].update(from: samples, count: samples.count)
        try file.write(from: buffer)
        return url
    }

    #if JOT_TINYASR
    // Opt in with an isolated directory containing the three expanded
    // artifacts from verification/transcription and the synthetic CAF.
    func testPinnedPacksAndTenMinuteRecording() async throws {
        guard let path = ProcessInfo.processInfo.environment["JOT_TINYASR_FIXTURES"] else {
            throw XCTSkip("Set JOT_TINYASR_FIXTURES for native inference")
        }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let runtime = TinyASRRuntime { pack in
            let model = root.appendingPathComponent(pack.model.filename)
            let vad = root.appendingPathComponent(pack.vad.filename)
            guard pack.model.expanded.matches(model), pack.vad.expanded.matches(vad) else {
                throw TranscriptionError.localModel("Invalid test artifacts")
            }
            return (model, vad)
        }
        let silence = try recording([Int16](repeating: 0, count: 16_001))
        var checked = [String]()
        for id in ["en-ru-uk", "fa"] {
            let pack = try XCTUnwrap(TinyASRCatalog.packs.first { $0.id == id })
            for language in pack.languages {
                let selection = try XCTUnwrap(TinyASRSelection(packID: pack.id, language: language))
                let heard = try await runtime.transcribe(cafURL: silence, selection: selection, until: .now + .seconds(30))
                XCTAssertEqual(heard, EngineTranscript(text: ""))
                checked.append(language)
            }
        }
        XCTAssertEqual(checked, ["en", "ru", "uk", "fa"])
        let selection = try XCTUnwrap(TinyASRSelection(packID: "en-ru-uk", language: "en"))
        let phrase = "Please bring the green notebook to our meeting on Friday morning."
        let expected = Array(repeating: phrase, count: 4).joined(separator: " ")
        for _ in 0..<2 {
            let heard = try await runtime.transcribe(cafURL: root.appendingPathComponent("ten-minutes.caf"),
                                                      selection: selection, until: .now + .seconds(120))
            XCTAssertEqual(heard, EngineTranscript(text: expected))
            await runtime.unloadIfIdle(after: .zero)
        }
    }
    #endif
}
