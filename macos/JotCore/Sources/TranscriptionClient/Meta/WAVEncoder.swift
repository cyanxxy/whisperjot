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
import Foundation

/// CAF → WAV, in memory, for the Meta Model API.
///
/// Meta's file endpoint takes exactly one encoding: "a RIFF/WAVE container
/// holding mono integer PCM at 16 kHz or 24 kHz". The capture CAF is already
/// 16 kHz mono Int16, so this is a re-wrap, not a transcode. The header is
/// written by hand rather than by AVAudioFile, which is free to add chunks
/// (FLLR, extensible format) that a strict parser could refuse.
public enum WAVEncoder {
    public enum EncodeError: Error, Equatable {
        case readFailed(String)
        /// Not something Meta accepts; resampling here would hide a capture bug.
        case unsupportedFormat(sampleRate: Double, channels: UInt32)
    }

    /// The rates Meta documents for WAV input.
    static let acceptedSampleRates: Set<Double> = [16_000, 24_000]

    public static func encode(cafURL: URL) throws -> Data {
        let reader: AVAudioFile
        do {
            reader = try AVAudioFile(forReading: cafURL, commonFormat: .pcmFormatInt16, interleaved: true)
        } catch {
            throw EncodeError.readFailed(String(describing: error))
        }
        let format = reader.processingFormat
        guard format.channelCount == 1, acceptedSampleRates.contains(format.sampleRate) else {
            throw EncodeError.unsupportedFormat(sampleRate: format.sampleRate, channels: format.channelCount)
        }

        var pcm = Data()
        pcm.reserveCapacity(Int(reader.length) * 2)
        do {
            let chunk = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65_536)!
            // Same EOF guard as FLACEncoder: read(into:) can throw a spurious
            // nilError at the end with an Int16 client format.
            while reader.framePosition < reader.length {
                try reader.read(into: chunk)
                if chunk.frameLength == 0 { break }
                let samples = chunk.int16ChannelData![0]
                pcm.append(UnsafeBufferPointer(start: samples, count: Int(chunk.frameLength)))
            }
        } catch {
            throw EncodeError.readFailed(String(describing: error))
        }
        return wav(pcm: pcm, sampleRate: Int(format.sampleRate))
    }

    /// A canonical 44-byte PCM header (mono, 16-bit, little-endian) + samples.
    static func wav(pcm: Data, sampleRate: Int) -> Data {
        let channels = 1
        let bitsPerSample = 16
        let blockAlign = channels * bitsPerSample / 8
        var out = Data(capacity: 44 + pcm.count)
        func append(_ string: String) { out.append(contentsOf: Array(string.utf8)) }
        func append32(_ value: Int) { withUnsafeBytes(of: UInt32(value).littleEndian) { out.append(contentsOf: $0) } }
        func append16(_ value: Int) { withUnsafeBytes(of: UInt16(value).littleEndian) { out.append(contentsOf: $0) } }
        append("RIFF")
        append32(36 + pcm.count)
        append("WAVE")
        append("fmt ")
        append32(16)
        append16(1) // WAVE_FORMAT_PCM
        append16(channels)
        append32(sampleRate)
        append32(sampleRate * blockAlign)
        append16(blockAlign)
        append16(bitsPerSample)
        append("data")
        append32(pcm.count)
        out.append(pcm)
        return out
    }
}
