// Copyright 2026 Google LLC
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

/// The metering read `floatChannelData?[0]` and SILENTLY RETURNED for anything
/// else. Because that same measurement fed the discard gate, a format change —
/// voice processing above all — would have left every peak at 0 and destroyed
/// every recording as "silence", with no error anywhere. These are the first
/// tests `AudioCaptureEngine` has ever had, and this is why they exist.
final class AudioMeteringTests: XCTestCase {

    private func buffer(
        format: AVAudioCommonFormat,
        sampleRate: Double = 16_000,
        channels: AVAudioChannelCount = 1,
        interleaved: Bool = false,
        fill: (AVAudioPCMBuffer) -> Void
    ) -> AVAudioPCMBuffer {
        // Above 2 channels the convenience initializer returns nil — it has no
        // layout to infer. Voice processing produces exactly such a buffer, so
        // the test has to build the layout explicitly.
        let fmt: AVAudioFormat
        if channels > 2 {
            let layout = AVAudioChannelLayout(
                layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)
            )!
            fmt = AVAudioFormat(
                commonFormat: format, sampleRate: sampleRate,
                interleaved: interleaved, channelLayout: layout
            )
        } else {
            fmt = AVAudioFormat(
                commonFormat: format, sampleRate: sampleRate,
                channels: channels, interleaved: interleaved
            )!
        }
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 512)!
        buf.frameLength = 512
        fill(buf)
        return buf
    }

    /// Full-scale square wave: RMS is 1.0 in float and 1.0 in Int16 — the two
    /// paths must agree, or the written peak and the tap peak would disagree and
    /// the migration comparison would be meaningless.
    func testFloatAndInt16AgreeOnTheSameSignal() {
        let floats = buffer(format: .pcmFormatFloat32) { buf in
            for index in 0..<Int(buf.frameLength) {
                buf.floatChannelData![0][index] = index % 2 == 0 ? 0.5 : -0.5
            }
        }
        let ints = buffer(format: .pcmFormatInt16, interleaved: true) { buf in
            for index in 0..<Int(buf.frameLength) {
                buf.int16ChannelData![0][index] = index % 2 == 0 ? 16_384 : -16_384
            }
        }
        let floatRMS = try! XCTUnwrap(AudioCaptureEngine.meanSquareRoot(of: floats))
        let intRMS = try! XCTUnwrap(AudioCaptureEngine.meanSquareRoot(of: ints))
        XCTAssertEqual(floatRMS, 0.5, accuracy: 0.01)
        XCTAssertEqual(intRMS, floatRMS, accuracy: 0.01,
                       "the tap peak and the written peak must measure the same thing")
    }

    /// The exact case that used to blind the meter: an Int16 tap buffer.
    /// It must produce a real level, not a silent zero.
    func testInt16BufferIsMeasuredNotSkipped() {
        let ints = buffer(format: .pcmFormatInt16, interleaved: true) { buf in
            for index in 0..<Int(buf.frameLength) {
                buf.int16ChannelData![0][index] = 8_000
            }
        }
        let rms = try! XCTUnwrap(AudioCaptureEngine.meanSquareRoot(of: ints))
        XCTAssertGreaterThan(AudioLevelCurve.level(fromRMS: rms), DictationCoordinator.silencePeakThreshold,
                             "this used to read as silence and discard the recording")
    }

    /// Digital silence really is silence — the safety fix must not invent energy.
    func testTrueSilenceMeasuresZero() {
        let quiet = buffer(format: .pcmFormatFloat32) { _ in }
        XCTAssertEqual(try! XCTUnwrap(AudioCaptureEngine.meanSquareRoot(of: quiet)), 0, accuracy: 0.0001)
    }

    /// A multi-channel buffer — the shape voice processing produces — is measured
    /// from channel 0 rather than refused.
    func testMultiChannelBufferMeasuresChannelZero() {
        let multi = buffer(format: .pcmFormatFloat32, channels: 3) { buf in
            for index in 0..<Int(buf.frameLength) {
                buf.floatChannelData![0][index] = 0.25
                buf.floatChannelData![1][index] = 0
                buf.floatChannelData![2][index] = 0
            }
        }
        XCTAssertEqual(try! XCTUnwrap(AudioCaptureEngine.meanSquareRoot(of: multi)), 0.25, accuracy: 0.01)
    }

    // MARK: - Mixing to mono

    /// A constant per channel, so a channel's level is its value.
    private func input(_ levels: [Float], interleaved: Bool = false) -> AVAudioPCMBuffer {
        buffer(format: .pcmFormatFloat32, channels: AVAudioChannelCount(levels.count), interleaved: interleaved) { buf in
            for (channel, level) in levels.enumerated() {
                for frame in 0..<Int(buf.frameLength) {
                    if interleaved {
                        buf.floatChannelData![0][frame * levels.count + channel] = level
                    } else {
                        buf.floatChannelData![channel][frame] = level
                    }
                }
            }
        }
    }

    private func mixedLevel(_ buffer: AVAudioPCMBuffer) throws -> Float {
        let format = try XCTUnwrap(ChannelMixer.monoFormat(for: buffer.format))
        let mixed = try XCTUnwrap(ChannelMixer.mix(buffer, to: format))
        XCTAssertEqual(mixed.frameLength, buffer.frameLength)
        return try XCTUnwrap(AudioCaptureEngine.meanSquareRoot(of: mixed))
    }

    /// The converter alone recorded every one of these but the first as silence.
    func testAVoiceOnAnyInputKeepsItsLevel() throws {
        for levels: [Float] in [[0.5, 0], [0, 0.5], [0, 0, 0.5, 0], [0.01, 0, 0, 0, 0, 0, 0, 0.5]] {
            XCTAssertEqual(try mixedLevel(input(levels)), 0.5, accuracy: 0.001, "\(levels)")
        }
        XCTAssertEqual(try mixedLevel(input([0, 0.5], interleaved: true)), 0.5, accuracy: 0.001)
    }

    func testTheSameVoiceOnBothInputsIsNotLouder() throws {
        XCTAssertEqual(try mixedLevel(input([0.8, 0.8])), 0.8, accuracy: 0.001)
    }

    /// One microphone wired with its poles swapped: a plain average is silence.
    func testOppositePolarityDoesNotCancelTheVoice() throws {
        XCTAssertEqual(try mixedLevel(input([0.5, -0.5])), 0.5, accuracy: 0.001)
        XCTAssertEqual(try mixedLevel(input([0.5, -0.4])), 0.5, accuracy: 0.001)
    }

    func testIntegerSamplesAreMixedToo() throws {
        let stereo = buffer(format: .pcmFormatInt16, channels: 2, interleaved: true) { buf in
            for frame in 0..<Int(buf.frameLength) { buf.int16ChannelData![0][frame * 2 + 1] = 16_384 }
        }
        // Channel 1 was never written; a fresh buffer is not promised to be zero.
        for frame in 0..<Int(stereo.frameLength) { stereo.int16ChannelData![0][frame * 2] = 0 }
        XCTAssertEqual(try mixedLevel(stereo), 0.5, accuracy: 0.001)
    }

    func testAMonoMicrophoneIsNotMixed() {
        XCTAssertNil(ChannelMixer.monoFormat(for: input([0.5]).format))
    }
}
