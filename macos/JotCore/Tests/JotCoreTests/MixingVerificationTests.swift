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

@MainActor
final class MixingVerificationTests: RetryFixture {
    // AVAudioPCMBuffer.stride and interleaved channel data, Apple
    // reference, reviewed 2026-12-26. Build samples without Accelerate.
    private func buffer(_ channels: [[Int16]], _ type: AVAudioCommonFormat, _ packed: Bool,
                        rate: Int = 16_000) throws -> AVAudioPCMBuffer {
        let count = UInt32(channels.count)
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | count))
        let format = AVAudioFormat(commonFormat: type, sampleRate: Double(rate), interleaved: packed, channelLayout: layout)
        let frames = try XCTUnwrap(channels.first?.count)
        let data = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        data.frameLength = data.frameCapacity
        XCTAssertEqual(data.stride, packed ? channels.count : 1)
        for (c, samples) in channels.enumerated() {
            for (i, sample) in samples.enumerated() {
                let plane = packed ? 0 : c
                let pos = packed ? i * channels.count + c : i
                switch type {
                case .pcmFormatFloat32: data.floatChannelData?[plane][pos] = Float(sample) / 32_768
                case .pcmFormatInt16: data.int16ChannelData?[plane][pos] = sample
                case .pcmFormatInt32: data.int32ChannelData?[plane][pos] = Int32(sample) * 65_536
                default: throw CocoaError(.fileReadUnsupportedScheme)
                }
            }
        }
        return data
    }

    private func verifyMix(_ channels: [[Int16]]) throws {
        func energy(_ samples: [Double]) -> Double {
            samples.reduce(0) { $0 + $1 * $1 }
        }
        let reference = channels.map { $0.map { Double($0) / 32_768 } }
        let powers = reference.map(energy)
        let peak = try XCTUnwrap(powers.max())
        let audible = reference.indices.filter { powers[$0] * 100 >= peak }
        var expected = reference[0].indices.map { i in
            audible.reduce(0.0) { $0 + reference[$1][i] } / Double(audible.count)
        }
        if 4 * energy(expected) < peak {
            expected = reference[try XCTUnwrap(powers.firstIndex(of: peak))]
        }
        for type in [AVAudioCommonFormat.pcmFormatInt16, .pcmFormatInt32, .pcmFormatFloat32] {
            for packed in [false, true] {
                let source = try buffer(channels, type, packed)
                let mono = try XCTUnwrap(ChannelMixer.monoFormat(for: source.format))
                let mixed = try XCTUnwrap(ChannelMixer.mix(source, to: mono))
                let output = try XCTUnwrap(mixed.floatChannelData?[0])
                let meter = try XCTUnwrap(AudioCaptureEngine.meanSquareRoot(of: source))
                XCTAssertEqual(mixed.frameLength, source.frameLength)
                XCTAssertEqual(mono.sampleRate, source.format.sampleRate)
                XCTAssertEqual(mono.channelCount, 1)
                XCTAssertEqual(Double(meter), sqrt(peak / Double(expected.count)), accuracy: 0.000002)
                let error = expected.indices.map { abs(Double(output[$0]) - expected[$0]) }.max() ?? 0
                XCTAssertLessThanOrEqual(error, 0.000002, "first samples=\(channels.map { $0[0] }), type=\(type), packed=\(packed)")
            }
        }
    }

    func testChannelPlacementAndPolarity() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let levels: [Int16] = [0, 1024, 8192, 16384, -16384]
        for width in 2...4 {
            for code in 0..<Int(pow(Double(levels.count), Double(width))) {
                var digits = code
                var channels = [[Int16]]()
                for _ in 0..<width {
                    let sample = levels[digits % levels.count]
                    digits /= levels.count
                    channels.append((0..<16).map { $0.isMultiple(of: 2) ? sample : -sample })
                }
                try verifyMix(channels)
            }
        }
        let signal = Speech.samples(seconds: 0.017, cutOff: true)
        for width in [2, 3, 4, 8] {
            for audible in 0..<width {
                var lanes = Array(repeating: [Int16](repeating: 0, count: signal.count), count: width)
                lanes[audible] = signal
                try verifyMix(lanes)
            }
        }
    }

    func testStuckInputSequences() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let silence: [Int16] = [0, 0, 0, 0]
        let words: [[Int16]] = [silence, [0, 1, 2, 3], [0, 1, 2, 4]]
        for packed in [false, true] {
            let inputs = try words.map { try buffer([silence, $0], .pcmFormatInt16, packed) }
            for code in 0..<2187 {
                var detector = StuckInputDetector()
                var digits = code, consecutive = 0, restarts = 0, prior = -1
                for _ in 0..<7 {
                    let next = digits % 3
                    digits /= 3
                    consecutive = prior == next && next != 0 ? consecutive + 1 : 0
                    let expected: StuckInputDetector.Verdict
                    if consecutive == 0 { expected = .fresh }
                    else if consecutive.isMultiple(of: 2) && restarts < 3 {
                        expected = restarts == 2 ? .giveUp : .restart
                        restarts += 1
                    } else { expected = .repeated }
                    XCTAssertEqual(detector.observe(inputs[next]), expected, "sequence=\(code), lane=\(packed)")
                    prior = next
                }
            }
        }
    }

    func testBothRepresentationsOfDigitalSilenceRemainExempt() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        for packed in [false, true] {
            for sign in [Float.zero, -Float.zero] {
                let input = try buffer([[0, 0], [0, 0]], .pcmFormatFloat32, packed)
                let data = try XCTUnwrap(input.floatChannelData)
                data[packed ? 0 : 1][packed ? 3 : 1] = sign
                XCTAssertEqual(AudioCaptureEngine.meanSquareRoot(of: input), 0)
                var detector = StuckInputDetector()
                let verdicts = (0..<7).map { _ in detector.observe(input) }
                XCTAssertEqual(verdicts, Array(repeating: .fresh, count: 7), "packed=\(packed), sign=\(sign.sign)")
            }
        }
    }
}

extension MixingVerificationTests {
    private static let rates = [8_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000, 88_200, 96_000]

    // Apple AVAudioConverter primeInfo and input status reference,
    // reviewed 2026-12-26. Drive the real conversion once per packet.
    // Ask the same converter for any remaining output at end of stream.
    private func converted(_ samples: [Int16], rate: Int, packets: [Int]) throws -> (body: [Int16], tail: [Int16]) {
        let input = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(rate),
                                               channels: 1, interleaved: true))
        let output = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                                channels: 1, interleaved: true))
        let converter = try XCTUnwrap(AVAudioConverter(from: input, to: output))
        var sent = [Int16](), tail = [Int16]()
        var cursor = 0, index = 0
        while cursor < samples.count {
            let count = min(packets[index % packets.count], samples.count - cursor)
            let source = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(count)))
            source.frameLength = source.frameCapacity
            let data = try XCTUnwrap(source.int16ChannelData?[0])
            for i in 0..<count { data[i] = samples[cursor + i] }
            let capacity = AVAudioFrameCount(Double(count) * (16_000 / Double(rate))) + 64
            let target = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity))
            try AudioCaptureEngine.convertBuffer(converter, source, target)
            let channel = try XCTUnwrap(target.int16ChannelData?[0])
            sent.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(target.frameLength)))
            cursor += count
            index += 1
        }
        // Include production finalization, then independently check for
        // any samples that would still be abandoned when the file closes.
        try AudioCaptureEngine.drain(converter) { buffer in
            guard let channel = buffer.int16ChannelData?[0] else { return XCTFail("Missing PCM") }
            sent.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
        let end = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: output, frameCapacity: 4096))
        for _ in 0..<8 {
            var error: NSError?
            let status = converter.convert(to: end, error: &error) { _, flag in
                flag.pointee = .endOfStream
                return nil
            }
            if let error { throw error }
            let channel = try XCTUnwrap(end.int16ChannelData?[0])
            tail.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(end.frameLength)))
            if status == .endOfStream { return (sent, tail) }
        }
        throw CocoaError(.fileReadUnknown)
    }

    func testResamplerReleasesAllAudioByStop() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        var issues = [String]()
        var observed = [String]()
        for rate in Self.rates {
            for tenths in [4, 10] {
                let samples = Speech.tone(hertz: 437, seconds: Double(tenths) / 10, rate: Double(rate))
                let target = 1600 * tenths
                for partition in [[rate / 10], [1024], [113, 512, 2047, 37], [samples.count]] {
                    let result = try converted(samples, rate: rate, packets: partition)
                    let combined = result.body + result.tail
                    let label = "\(rate)/\(tenths)/\(partition.first ?? 0): \(result.body.count)+\(result.tail.count)"
                    if partition == [rate / 10] || partition == [samples.count] { observed.append(label) }
                    XCTAssertLessThanOrEqual(abs(combined.count - target), 1, label)
                    let crossings = zip(combined, combined.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
                    XCTAssertLessThanOrEqual(abs(Double(crossings) - Double(tenths) * 43.7), 2, label)
                    if result.tail.contains(where: { abs(Int($0)) > 500 }) {
                        issues.append(label)
                    }
                }
            }
        }
        XCTAssertTrue(issues.isEmpty, "\(issues.count)/72 nonempty tails. \(observed.joined(separator: " | "))")
    }
}

extension MixingVerificationTests {
    func testEveryFourHundredMillisecondRecordingReachesTheService() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        var lost = [String]()
        for rate in Self.rates {
            let sound = Speech.tone(hertz: 437, seconds: 0.4, rate: Double(rate))
            XCTAssertEqual(sound.count * 5, rate * 2)
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(rate),
                                                      channels: 1, interleaved: true))
            let inputs = ScriptedMicrophones([.speaking(sound, format: format)])
            let engine = AudioCaptureEngine(makeGraph: { inputs.next() })
            let service = ScriptedTranscription()
            let inserter = DictationCoordinatorTests.FakeInserter()
            let coordinator = DictationCoordinator(
                audioFactory: { engine }, transcription: service, insertion: inserter,
                noiseHandlingEnabled: { false }, currentProvider: { .gemini }, secureInputActive: { false })
            let history = try XCTUnwrap(store)
            var duration: Double?
            coordinator.onSessionUpdate = { meta, folder in
                if meta.status == .recorded { duration = meta.audioDurationSeconds }
                history.upsert(meta: meta, folder: folder)
            }
            coordinator.onSessionDiscard = { id in history.delete(id: id.uuidString, removeFolder: false) }
            XCTAssertTrue(coordinator.handle(.begin))
            let folder = try XCTUnwrap(coordinator.activeSessionFolder)
            let deadline = Date().addingTimeInterval(5)
            while !inputs.finished && Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(inputs.finished)
            coordinator.handle(.finalize)
            while !coordinator.state.isTerminal && Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(coordinator.state.isTerminal)
            history.reindex()
            let seconds = try XCTUnwrap(duration)
            let frames = Int((seconds * 16000).rounded())
            let audio = FileManager.default.fileExists(atPath: FileLayout.audioCAF(in: folder).path)
            let rows = history.records()
            if service.callCount != 1 || inserter.insertedText == nil || !audio || rows.count != 1 {
                lost.append("\(rate) Hz, \(frames) frames, \(service.callCount) calls, audio=\(audio), rows=\(rows.count), \(coordinator.state)")
            }
            XCTAssertTrue(history.deleteAll(removeFolders: true))
        }
        XCTAssertTrue(lost.isEmpty, "\(lost.count) of 9: \(lost.joined(separator: " | "))")
    }
}
