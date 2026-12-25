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

import Accelerate
import AVFoundation

/// Mixes a multi-channel microphone down to one channel.
///
/// `AVAudioConverter` keeps the first channel of a stereo input and drops the
/// second, and with its `downmix` on it still returned silence for four
/// discrete channels (measured on macOS 27.2, 2026-12-24). A voice on input 2
/// of an audio interface was recorded as silence.
///
/// The channels are averaged, but only those within 20 dB of the loudest: a
/// plain average would turn one microphone on an eight-input interface down by
/// 18 dB, and add the noise of the seven empty inputs. Two inputs carrying one
/// voice with opposite polarity cancel out, so a mix that comes out much
/// quieter than its loudest channel is replaced by that channel.
enum ChannelMixer {
    private static let audibleShare: Float = 0.1
    private static let cancelledShare: Float = 0.5

    /// The mono format for `format`, or nil when it is mono already or its
    /// samples cannot be read here.
    static func monoFormat(for format: AVAudioFormat) -> AVAudioFormat? {
        guard format.channelCount > 1 else { return nil }
        switch format.commonFormat {
        case .pcmFormatFloat32, .pcmFormatInt16, .pcmFormatInt32:
            return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false)
        default:
            return nil
        }
    }

    static func mix(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frames = Int(buffer.frameLength)
        guard frames > 0,
              let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameLength),
              let mixed = out.floatChannelData?[0] else { return nil }
        let channels = (0..<Int(buffer.format.channelCount)).compactMap { samples(of: $0, in: buffer) }
        guard !channels.isEmpty else { return nil }

        let levels = channels.map { vDSP.rootMeanSquare($0) }
        let loudest = levels.max() ?? 0
        let audible = zip(channels, levels).filter { $0.1 >= loudest * audibleShare }.map(\.0)
        out.frameLength = buffer.frameLength
        vDSP_vclr(mixed, 1, vDSP_Length(frames))
        var gain = 1 / Float(audible.count)
        for channel in audible {
            vDSP_vsma(channel, 1, &gain, mixed, 1, mixed, 1, vDSP_Length(frames))
        }
        var mixedLevel: Float = 0
        vDSP_rmsqv(mixed, 1, &mixedLevel, vDSP_Length(frames))
        if mixedLevel < loudest * cancelledShare, let index = levels.firstIndex(of: loudest) {
            channels[index].withUnsafeBufferPointer { mixed.update(from: $0.baseAddress!, count: frames) }
        }
        return out
    }

    private static func samples(of channel: Int, in buffer: AVAudioPCMBuffer) -> [Float]? {
        let interleaved = buffer.format.isInterleaved
        let stride = interleaved ? Int(buffer.format.channelCount) : 1
        let plane = interleaved ? 0 : channel
        let offset = interleaved ? channel : 0
        let count = vDSP_Length(buffer.frameLength)
        var out = [Float](repeating: 0, count: Int(count))
        var scale: Float
        if let data = buffer.floatChannelData {
            scale = 1
            vDSP_vsmul(data[plane] + offset, stride, &scale, &out, 1, count)
        } else if let data = buffer.int16ChannelData {
            scale = 1 / 32_768
            vDSP_vflt16(data[plane] + offset, stride, &out, 1, count)
            vDSP.multiply(scale, out, result: &out)
        } else if let data = buffer.int32ChannelData {
            scale = 1 / 2_147_483_648
            vDSP_vflt32(data[plane] + offset, stride, &out, 1, count)
            vDSP.multiply(scale, out, result: &out)
        } else {
            return nil
        }
        return out
    }
}
