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

import Foundation

/// The documented ceilings on one transcription request, in one place.
///
/// A dictation's LENGTH is already bounded: F20 stops recording at
/// `DictationCoordinator.recordingCapSeconds` (10:00, warned at 9:00) and
/// transcribes what exists. That cap is the reason none of this is a routine
/// failure, and it is deliberately not duplicated here.
///
/// What the cap does not bound is BYTES. Ten minutes of 16 kHz mono is ~9.6 MB
/// as typical FLAC but approaches the 19.2 MB of raw PCM when the audio barely
/// compresses (a noisy room, music, a fan), and Gemini inlines it base64 — 4/3
/// of that — against a 20 MB request. Meta's own limit is exactly 10 minutes,
/// which the trailing-speech capture can tip a capped recording just past.
///
/// So the ceilings are checked HERE, before the upload. Otherwise the whole
/// recording uploads, the server rejects it on size, and — until the error
/// taxonomy was fixed alongside this — the row re-uploaded the same oversized
/// body on every drain. A recording that cannot be sent is refused with a
/// message that says why and leaves the audio in History.
///
/// Sources, all read 2026-11-05:
///  - Gemini: "Maximum request size is 20 MB total" — docs/audio. (The newer
///    file-input-methods page says 100 MB and does not say whether that is
///    before or after base64; the two pages conflict, so the stricter,
///    older-but-explicit figure is used.)
///  - OpenAI: 25 MB per file; the enforced error names 26214400 bytes —
///    api/reference/.../transcriptions/create.
///  - Meta Muse: 10 minutes / 32 MB — dev.meta.ai transcribe reference.
///  - OpenRouter: 25 MB per multipart upload, "the same cap OpenAI
///    enforces" — the speech-to-text guide, read 2026-11-12.
///  - ElevenLabs, Microsoft, xAI: no byte ceiling is documented for the
///    operations this app calls, so only the app-wide duration cap applies.
public enum AudioLimits {
    public enum Provider: String, Sendable, CaseIterable {
        case gemini, openAI, elevenLabs, microsoft, grok, meta, openRouter, parakeet
    }

    /// Byte ceiling on one request body, where the vendor documents one.
    static func requestCeilingBytes(_ provider: Provider) -> Int? {
        switch provider {
        case .gemini: return 20 * 1_000_000
        case .openAI, .openRouter: return 26_214_400 // 25 MiB, the figure OpenAI's error names
        case .meta: return 32 * 1_000_000
        case .elevenLabs, .microsoft, .grok, .parakeet: return nil
        }
    }

    /// Duration ceiling the vendor documents, where it is stricter than ours.
    static func durationCeiling(_ provider: Provider) -> TimeInterval? {
        switch provider {
        case .meta: return 10 * 60
        case .gemini, .openAI, .elevenLabs, .microsoft, .grok, .openRouter, .parakeet: return nil
        }
    }

    /// Bytes a base64 payload occupies, which is what an inlined request
    /// actually spends against its ceiling.
    static func base64Size(_ bytes: Int) -> Int { (bytes + 2) / 3 * 4 }

    /// The byte-only API assumes the microphone's 16 kHz capture format.
    public static func pcm16Duration(bytes: Int) -> TimeInterval {
        pcm16Duration(bytes: bytes, sampleRate: 16_000)
    }

    /// Only for WAVEncoder's fixed 44-byte mono PCM16 header. WAVEFORMATEX
    /// nSamplesPerSec starts four bytes into fmt (Microsoft Learn, 2026-12-30).
    static func pcm16Duration(wav: Data) -> TimeInterval {
        guard wav.count >= 44 else { return 0 }
        let rate = wav.withUnsafeBytes {
            Double(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 24, as: UInt32.self)))
        }
        // Keep the conservative capture-rate estimate for unrecognized headers.
        guard WAVEncoder.acceptedSampleRates.contains(rate) else { return pcm16Duration(bytes: wav.count) }
        return pcm16Duration(bytes: wav.count, sampleRate: rate)
    }

    private static func pcm16Duration(bytes: Int, sampleRate: Double) -> TimeInterval {
        guard bytes > 44 else { return 0 }
        return Double(bytes - 44) / (sampleRate * 2)
    }

    /// For providers that inline the audio as base64 in a JSON body.
    public static func checkInlineRequest(audioBytes: Int, provider: Provider) throws {
        guard let ceiling = requestCeilingBytes(provider) else { return }
        // A little room for the rest of the envelope (model, config, keyterms).
        let budget = ceiling - 64 * 1024
        guard base64Size(audioBytes) <= budget else {
            throw tooLarge(provider: provider, bytes: audioBytes, ceiling: ceiling)
        }
    }

    /// For providers that upload the audio as multipart, where the bytes are
    /// spent as-is.
    public static func checkUpload(audioBytes: Int, provider: Provider) throws {
        guard let ceiling = requestCeilingBytes(provider) else { return }
        guard audioBytes <= ceiling - 64 * 1024 else {
            throw tooLarge(provider: provider, bytes: audioBytes, ceiling: ceiling)
        }
    }

    /// For the provider-specific duration caps, checked before encoding so a
    /// doomed recording is not even converted.
    public static func checkDuration(_ seconds: TimeInterval, provider: Provider) throws {
        guard let ceiling = durationCeiling(provider), seconds > ceiling else { return }
        throw TranscriptionError.badRequest(
            "This recording is \(minutes(seconds)) long and \(label(provider)) accepts \(minutes(ceiling)). "
            + Self.limitAdvice
        )
    }

    static func unsupportedMedia(_ detail: String) -> TranscriptionError {
        .badRequest(detail + " " + limitAdvice)
    }

    /// Audio size, duration and format refusals cannot be repaired by
    /// removing vocabulary or language hints.
    public static func isLimitMessage(_ message: String) -> Bool {
        message.hasSuffix(Self.limitAdvice)
    }

    private static let limitAdvice = "The audio is in History — switch provider in Settings to transcribe it."

    private static func tooLarge(provider: Provider, bytes: Int, ceiling: Int) -> TranscriptionError {
        .badRequest(
            "This recording is too large for \(label(provider)) "
            + "(\(megabytes(bytes)) of audio against a \(megabytes(ceiling)) request limit). "
            + Self.limitAdvice
        )
    }

    static func label(_ provider: Provider) -> String {
        switch provider {
        case .gemini: return "Gemini"
        case .openAI: return "OpenAI"
        case .elevenLabs: return "ElevenLabs"
        case .microsoft: return "Microsoft"
        case .grok: return "Grok"
        case .meta: return "Meta Muse"
        case .openRouter: return "OpenRouter"
        case .parakeet: return "Parakeet"
        }
    }

    static func megabytes(_ bytes: Int) -> String {
        String(format: "%.0f MB", Double(bytes) / 1_000_000)
    }

    static func minutes(_ seconds: TimeInterval) -> String {
        let whole = Int(seconds.rounded())
        return whole % 60 == 0 ? "\(whole / 60) min" : "\(whole / 60) min \(whole % 60)s"
    }
}
