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

@MainActor
final class EncodingVerificationTests: RetryFixture {
    func testMultipartPreservesFileBytesAndFieldOrder() {
        let payload = Data((0..<65537).map { UInt8(truncatingIfNeeded: $0) })
        for size in [0, 1, 2, 255, 256, 4095, 4096, 4097, 65535, 65536, 65537] {
            for kind in ["wav", "flac"] {
                for field in ["audio", "file"] {
                    var form = Multipart(boundary: "test")
                    form.field("model", "fixture")
                    form.field("term", "café")
                    form.file(field, filename: "sample.\(kind)", contentType: "audio/\(kind)", data: payload.prefix(size))
                    let body = form.finished()
                    let prefix = "--test\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nfixture\r\n"
                        + "--test\r\nContent-Disposition: form-data; name=\"term\"\r\n\r\ncafé\r\n"
                        + "--test\r\nContent-Disposition: form-data; name=\"\(field)\"; filename=\"sample.\(kind)\"\r\n"
                        + "Content-Type: audio/\(kind)\r\n\r\n"
                    let expected = Data(prefix.utf8) + payload.prefix(size) + Data("\r\n--test--\r\n".utf8)
                    XCTAssertEqual(body, expected)
                    XCTAssertEqual(form.finished(), body)
                }
            }
        }
    }

    // AVAudioFile read(into:frameCount:) and framePosition, Apple
    // reference, checked 2026-12-26. Every input lives in the test root.
    private func write(_ samples: [Int16], rate: Int = 16_000) throws -> URL {
        let url = root.appendingPathComponent("source.caf")
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(rate),
                                                 channels: 1, interleaved: true))
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = buffer.frameCapacity
        let channel = try XCTUnwrap(buffer.int16ChannelData)
        channel[0].update(from: samples, count: samples.count)
        try file.write(from: buffer)
        return url
    }

    private func check(_ data: Data, against samples: ArraySlice<Int16>) throws {
        let url = root.appendingPathComponent("verification.flac")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        XCTAssertEqual(file.length, Int64(samples.count))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65536))
        var cursor = samples.startIndex
        while cursor < samples.endIndex {
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(65536, samples.endIndex - cursor)))
            guard buffer.frameLength > 0 else { return XCTFail("Truncated FLAC at \(cursor)") }
            let channel = try XCTUnwrap(buffer.int16ChannelData)
            let pcm = UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength))
            let end = cursor + pcm.count
            guard pcm.elementsEqual(samples[cursor..<end]) else { return XCTFail("Sample mismatch at block \(cursor)") }
            cursor = end
        }
    }

    func testEverySeamAroundTheReadBoundary() throws {
        let samples = (0..<131_075).map { Int16(truncatingIfNeeded: $0 * 19753) }
        let source = try write(samples)
        let original = try Data(contentsOf: source)
        var missing = [Int]()
        for start in [0, 1, 4095, 4096, 4097, 65535, 65536, 65537] {
            for length in [1, 2, 4095, 4096, 4097, 4607, 4608, 4609, 6400, 65535, 65536, 65537] {
                let end = start + length
                let flac = try AudioUpload.flac(from: source, frames: Int64(start)..<Int64(end))
                if flac.count <= 42 {
                    missing.append(length)
                    continue
                }
                try check(flac, against: samples[start..<end])
            }
        }
        XCTAssertThrowsError(try AudioUpload.flac(from: source, frames: -1..<5))
        XCTAssertThrowsError(try AudioUpload.flac(from: source, frames: 1..<131_076))
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasSuffix(".flac") })
        XCTAssertTrue(missing.isEmpty, "\(missing.count) ranges returned no FLAC frames. Lengths=\(Set(missing).sorted())")
    }

    func testRecoveryPurgesPlayableAbandonedFlacWhenTheAnswerIsDurable() async throws {
        let samples = Speech.samples(seconds: 1)
        let folder = try makeRow(.recorded, audio: false)
        let source = FileLayout.audioCAF(in: folder)
        try FileManager.default.moveItem(at: write(samples), to: source)
        let orphan = folder.appendingPathComponent("audio.\(UUID().uuidString).flac")
        _ = try FLACEncoder.encode(cafURL: source, flacURL: orphan)
        try check(Data(contentsOf: orphan), against: samples[...])
        let scanner = RecoveryScanner(store: store, transcription: stub, audioRetentionDays: { -1 },
                                      currentProvider: { .gemini })
        await scanner.scanAndRecover()
        XCTAssertEqual(stub.callCount, 1)
        XCTAssertEqual(meta(folder).status, .recovered)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertFalse(FileLayout.hasAudio(in: folder))
        XCTAssertEqual(RetentionPolicy(audioRetentionDays: -1).purgeExpiredAudio(cleanOrphans: true), 0)
    }

    func testInterruptedRecordingReachesTheRequestWithAudio() async throws {
        let client = GeminiClient(apiKey: { "fixture" }, protocolClasses: [ScriptedReplies.self])
        let scanner = RecoveryScanner(store: store, transcription: GeminiTranscriptionService(client: client),
                                      audioRetentionDays: { 0 }, currentProvider: { .gemini })
        defer { ScriptedReplies.load([]) }
        for count in [4096, 4607, 4608, 6400] {
            let samples = (0..<count).map { Int16(truncatingIfNeeded: $0 * 271) }
            let folder = try makeRow(.recorded, audio: false)
            let source = FileLayout.audioCAF(in: folder)
            try FileManager.default.moveItem(at: write(samples), to: source)
            var old = meta(folder)
            old.runID = nil
            old.provider = "gemini"
            old.audioDurationSeconds = Double(count) / 16000
            XCTAssertTrue(old.write(to: folder))
            store.upsert(meta: old, folder: folder)
            ScriptedReplies.load([(200, [:], #"{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"words"}]}]}"#)])
            await scanner.scanAndRecover()
            XCTAssertTrue(try GGUFEngine.samples(of: source).elementsEqual(samples.map { Float($0) / 32768 }))
            let body = try XCTUnwrap(ScriptedReplies.bodies.first)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
            let part = try XCTUnwrap((json["input"] as? [[String: Any]])?.first)
            let flac = try XCTUnwrap((part["data"] as? String).flatMap { Data(base64Encoded: $0) })
            if flac.count <= 42 {
                XCTFail("\(count) saved samples, \(flac.count) bytes sent, no FLAC frames")
            } else {
                try check(flac, against: samples[...])
            }
            XCTAssertTrue(store.delete(id: old.id.uuidString, removeFolder: true))
        }
    }

    func testMetaDurationUsesTheRateInTheEncodedFile() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["JOT_VERIFY"] != "1", "Run scripts/verify.sh for both accepted sample rates")
        for rate in [16_000, 24_000] {
            for frames in [400 * rate, 401 * rate, 600 * rate, 600 * rate + 1] {
                let input = [Int16](repeating: 7, count: frames)
                let wav = try WAVEncoder.encode(cafURL: write(input, rate: rate))
                XCTAssertEqual(wav.count, 44 + input.count * 2)
                let encodedRate = wav[24..<28].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
                XCTAssertEqual(Int(encodedRate), rate)
                let duration = AudioLimits.pcm16Duration(wav: wav)
                XCTAssertEqual(duration, Double(frames) / Double(rate))
                // Apply the same two local checks as MetaClient.transcribe.
                XCTAssertNoThrow(try AudioLimits.checkUpload(audioBytes: wav.count, provider: .meta))
                if frames > 600 * rate {
                    XCTAssertThrowsError(try AudioLimits.checkDuration(duration, provider: .meta))
                } else {
                    XCTAssertNoThrow(try AudioLimits.checkDuration(duration, provider: .meta))
                }
            }
        }
    }

    private func splitFixture() -> (pcm: [Int16], split: Int) {
        var state: UInt64 = 73
        var pcm = [Int16](repeating: 0, count: 600 * 16_000)
        for i in pcm.indices {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            pcm[i] = Int16(truncatingIfNeeded: state >> 32)
        }
        let quiet = pcm.count / 2 + 19 * 1600
        for i in quiet..<(quiet + 1600) { pcm[i] = 0 }
        let split = quiet + 800
        return (pcm, split)
    }

    func testLanguageChangeDuringFirstUploadCannotRejectTheSecondPart() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let source = try write(splitFixture().pcm)
        let defaults = UserDefaults.standard
        let keys = ["spokenLanguages", "dictionaryEntries", "smartTranscription", "endpointOverride", "transcribeModelOverride"]
        let previous = keys.map { defaults.object(forKey: $0) }
        for key in keys { defaults.removeObject(forKey: key) }
        defer {
            for (key, value) in zip(keys, previous) { defaults.set(value, forKey: key) }
            ScriptedReplies.load([])
        }
        let pieces = ["start", "না"]
        for change in [false, true] {
            SettingsStore().setSpokenLanguages(SpokenLanguages(["bn"]))
            ScriptedReplies.load((pieces + ["replacement"]).map { word in
                (200, [:], #"{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"\#(word)"}]}]}"#)
            })
            // The first HTTP request starts after the first part's plausibility
            // predicate was captured and before the next part starts.
            let client = GeminiClient(apiKey: {
                if change { SettingsStore().setSpokenLanguages(SpokenLanguages(["en"])) }
                return "fixture"
            }, protocolClasses: [ScriptedReplies.self])
            let service = GeminiTranscriptionService(client: client)
            let heard = try await service.transcribe(audioURL: source, durationSeconds: 600, context: DictationContext())
            XCTAssertEqual(heard.rawTranscript, LiveProtocol.joinFinals(pieces), "changed settings: \(change)")
            XCTAssertEqual(ScriptedReplies.served, 2, "changed settings: \(change)")
        }
    }

    func testFullLengthGeminiRequestSplitsAtTheQuietIntervalAndPreservesEveryFrame() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["JOT_VERIFY"] != "1", "Run scripts/verify.sh for the ten-minute fixture")
        let (pcm, split) = splitFixture()
        let source = try write(pcm)
        let original = try Data(contentsOf: source)
        let defaults = UserDefaults.standard
        let keys = ["spokenLanguages", "dictionaryEntries", "smartTranscription", "endpointOverride", "transcribeModelOverride"]
        let previous = keys.map { defaults.object(forKey: $0) }
        for key in keys { defaults.removeObject(forKey: key) }
        defer {
            for (key, value) in zip(keys, previous) { defaults.set(value, forKey: key) }
            ScriptedReplies.load([])
        }
        // Gemini Interactions and inline audio guides, checked 2026-12-26.
        // The injected URLProtocol accepts every request and never opens a socket.
        ScriptedReplies.load(["first", "last"].map { word in
            (200, [:], "{\"status\":\"completed\",\"steps\":[{\"type\":\"model_output\",\"content\":[{\"type\":\"text\",\"text\":\"\(word)\"}]}]}")
        })
        let service = GeminiTranscriptionService(client: GeminiClient(apiKey: { "fixture" }, protocolClasses: [ScriptedReplies.self]))
        let result = try await service.transcribe(audioURL: source, durationSeconds: 600, context: DictationContext())
        XCTAssertEqual(result.rawTranscript, "first last")
        XCTAssertFalse(result.isPartial)
        XCTAssertEqual(ScriptedReplies.served, 2)
        XCTAssertEqual(ScriptedReplies.bodies.count, 2)
        for (index, body) in ScriptedReplies.bodies.enumerated() {
            let bytes = try XCTUnwrap(body.data(using: .isoLatin1))
            XCTAssertLessThanOrEqual(bytes.count, 20_000_000)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(json["store"] as? Bool, false)
            let input = try XCTUnwrap((json["input"] as? [[String: Any]])?.first)
            XCTAssertEqual(input["mime_type"] as? String, "audio/flac")
            let audio = try XCTUnwrap((input["data"] as? String).flatMap { Data(base64Encoded: $0) })
            try check(audio, against: index == 0 ? pcm[..<split] : pcm[split...])
        }
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasSuffix(".flac") })
    }
}
