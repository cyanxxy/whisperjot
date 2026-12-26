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

/// CAF → FLAC transcode at key-up. Measured: 5ms/14ms/231ms for 5s/30s/10min —
/// invisible inside the latency budget.
public enum FLACEncoder {
    public struct Output: Sendable {
        public let url: URL
        public let byteCount: Int
        public let encodeSeconds: Double
    }

    public enum EncodeError: Error {
        case readFailed(String)
        case writeFailed(String)
    }

    // RFC 9639 §§8.2, 9.1, 9.2.4 and 9.3, reviewed 2026-12-26.
    // One verbatim frame preserves even a single sample without padding.
    private static func shortRecording(_ samples: UnsafeBufferPointer<Int16>) -> Data {
        func bigEndian<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
            withUnsafeBytes(of: value.bigEndian) { Array($0) }
        }
        func crc<T: FixedWidthInteger & UnsignedInteger>(_ bytes: Data, polynomial: T) -> T {
            var value: T = 0
            let high: T = 1 << (T.bitWidth - 1)
            for byte in bytes {
                value ^= T(byte) << (T.bitWidth - 8)
                for _ in 0..<8 {
                    value = value & high == 0 ? value << 1 : (value << 1) ^ polynomial
                }
            }
            return value
        }

        // STREAMINFO, fixed block size. The final block may be shorter.
        var data = Data("fLaC".utf8)
        data.append(contentsOf: [0x80, 0, 0, 34])
        let block = bigEndian(UInt16(4608))
        data.append(contentsOf: block + block)
        data.append(Data(count: 6)) // unknown encoded frame sizes
        let format = (UInt64(16_000) << 44) | (UInt64(15) << 36) | UInt64(samples.count)
        data.append(contentsOf: bigEndian(format))
        data.append(Data(count: 16)) // optional checksum omitted

        // Fixed frame 0, explicit 16-bit block length, mono, signed 16-bit.
        // Repeat the 16 kHz rate explicitly. Core Audio fails to read
        // a solitary frame that inherits the rate from STREAMINFO.
        var frame = Data([0xff, 0xf8, 0x75, 0x08, 0])
        frame.append(contentsOf: bigEndian(UInt16(samples.count - 1)))
        frame.append(crc(frame, polynomial: 0x07))
        frame.append(0x02) // verbatim subframe
        for sample in samples { frame.append(contentsOf: bigEndian(sample)) }
        frame.append(contentsOf: bigEndian(crc(frame, polynomial: UInt16(0x8005))))
        data.append(frame)
        return data
    }

    public static func encode(cafURL: URL, flacURL: URL, frames: Range<Int64>? = nil) throws -> Output {
        let started = Date()
        try? FileManager.default.removeItem(at: flacURL)

        let reader: AVAudioFile
        do {
            reader = try AVAudioFile(forReading: cafURL, commonFormat: .pcmFormatInt16, interleaved: true)
        } catch {
            throw EncodeError.readFailed(String(describing: error))
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatFLAC,
            AVSampleRateKey: reader.processingFormat.sampleRate,
            AVNumberOfChannelsKey: reader.processingFormat.channelCount,
        ]
        do {
            // AVAudioFile.framePosition and read(into:frameCount:),
            // Apple documentation checked 2026-12-25. Never read beyond
            // the requested segment or silently accept a short recording.
            let range = frames ?? 0..<reader.length
            guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= reader.length,
                  let chunk = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: 65_536)
            else { throw EncodeError.readFailed("Invalid FLAC frame range or buffer") }
            if range.lowerBound != 0 { reader.framePosition = range.lowerBound }
            // The system encoder can close with just a header when recovery
            // supplies less than one block of our 16 kHz mono master.
            if range.count < 4608, reader.processingFormat.channelCount == 1,
               reader.processingFormat.sampleRate == 16_000 {
                try reader.read(into: chunk, frameCount: AVAudioFrameCount(range.count))
                guard chunk.frameLength == range.count, let pcm = chunk.int16ChannelData?[0] else {
                    throw EncodeError.readFailed("Truncated recording")
                }
                let data = shortRecording(UnsafeBufferPointer(start: pcm, count: range.count))
                try data.write(to: flacURL)
                return Output(url: flacURL, byteCount: data.count, encodeSeconds: Date().timeIntervalSince(started))
            }
            let writer = try AVAudioFile(
                forWriting: flacURL, settings: settings,
                commonFormat: .pcmFormatInt16, interleaved: true
            )
            while reader.framePosition < range.upperBound {
                let count = min(Int64(chunk.frameCapacity), range.upperBound - reader.framePosition)
                try reader.read(into: chunk, frameCount: AVAudioFrameCount(count))
                guard chunk.frameLength > 0 else { throw EncodeError.readFailed("Unexpected end of recording") }
                try writer.write(from: chunk)
            }
            // Apple AVAudioFile.close(), checked 2026-12-26. Finalize the
            // compressed file before reading its size or handing it to upload.
            writer.close()
        } catch let error as EncodeError {
            throw error
        } catch {
            throw EncodeError.writeFailed(String(describing: error))
        }

        let bytes = ((try? FileManager.default.attributesOfItem(atPath: flacURL.path))?[.size] as? Int) ?? 0
        guard bytes > 42 else { throw EncodeError.writeFailed("No encoded audio frames") }
        return Output(url: flacURL, byteCount: bytes, encodeSeconds: Date().timeIntervalSince(started))
    }
}
