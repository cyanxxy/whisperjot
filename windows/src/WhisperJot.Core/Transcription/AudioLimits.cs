// Copyright 2026 Google LLC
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

using System.Globalization;
using WhisperJot.Core.Settings;

namespace WhisperJot.Core.Transcription;

/// <summary>
/// The documented ceilings on one transcription request, in one place.
/// <para>
/// A dictation's LENGTH is already bounded: F20 stops recording at the
/// coordinator's recording cap (10:00, warned at 9:00) and transcribes what
/// exists. That cap is the reason none of this is a routine failure, and it is
/// deliberately not duplicated here.
/// </para>
/// <para>
/// What the cap does not bound is BYTES. Ten minutes of 16 kHz mono is ~9.6 MB
/// as typical FLAC but approaches the 19.2 MB of raw PCM when the audio barely
/// compresses (a noisy room, music, a fan), and Gemini inlines it base64 — 4/3
/// of that — against a 20 MB request. Meta's own limit is exactly 10 minutes,
/// which the trailing-speech capture can tip a capped recording just past.
/// </para>
/// <para>
/// So the ceilings are checked HERE, before the upload. Otherwise the whole
/// recording uploads, the server rejects it on size, and the row re-uploads the
/// same oversized body on every drain. A recording that cannot be sent is
/// refused with a message that says why and leaves the audio in History.
/// </para>
/// <para>
/// Sources, all read 2026-11-05:
/// Gemini — "Maximum request size is 20 MB total" (docs/audio; the newer
/// file-input-methods page says 100 MB and does not say whether that is before
/// or after base64, so the stricter explicit figure is used).
/// OpenAI — 25 MB per file; the enforced error names 26214400 bytes.
/// Meta Muse — 10 minutes / 32 MB (dev.meta.ai transcribe reference).
/// OpenRouter — 25 MB per multipart upload, "the same cap OpenAI enforces"
/// (speech-to-text guide, read 2026-11-12).
/// ElevenLabs, Microsoft, xAI — no byte ceiling is documented for the
/// operations this app calls, so only the app-wide duration cap applies.
/// </para>
/// </summary>
public static class AudioLimits
{
    /// <summary>Room for the rest of the envelope (model, config, keyterms).</summary>
    private const int EnvelopeHeadroomBytes = 64 * 1024;

    /// <summary>How every refusal here ends, and what tells one from the service's own.</summary>
    private const string LimitAdvice = "The audio is in History — switch provider in Settings to transcribe it.";

    private const double Pcm16BytesPerSecond = 16_000.0 * 2;

    /// <summary>The WAV header this app writes, which is not audio.</summary>
    private const int WavHeaderBytes = 44;

    /// <summary>Byte ceiling on one request body, where the vendor documents one.</summary>
    internal static int? RequestCeilingBytes(TranscriptionProvider provider) => provider switch
    {
        TranscriptionProvider.Gemini => 20 * 1_000_000,
        TranscriptionProvider.OpenAI or TranscriptionProvider.OpenRouter => 26_214_400, // 25 MiB, the figure OpenAI's error names
        TranscriptionProvider.Meta => 32 * 1_000_000,
        _ => null,
    };

    /// <summary>Duration ceiling the vendor documents, where it is stricter than ours.</summary>
    internal static TimeSpan? DurationCeiling(TranscriptionProvider provider) =>
        provider is TranscriptionProvider.Meta ? TimeSpan.FromMinutes(10) : null;

    /// <summary>
    /// Bytes a base64 payload occupies, which is what an inlined request
    /// actually spends against its ceiling.
    /// </summary>
    internal static int Base64Size(int bytes) => ((bytes + 2) / 3) * 4;

    /// <summary>
    /// Audio in an uncompressed 16 kHz mono Int16 payload — the format every
    /// capture in this app produces, so a byte count is an exact duration rather
    /// than an estimate. The WAV header is subtracted when present; being a
    /// fraction of a second out either way cannot matter against a ten-minute
    /// ceiling.
    /// </summary>
    public static TimeSpan Pcm16Duration(int bytes) =>
        TimeSpan.FromSeconds(Math.Max(0, bytes - WavHeaderBytes) / Pcm16BytesPerSecond);

    /// <summary>For providers that inline the audio as base64 in a JSON body.</summary>
    public static void CheckInlineRequest(int audioBytes, TranscriptionProvider provider)
    {
        if (RequestCeilingBytes(provider) is not { } ceiling)
        {
            return;
        }
        if (Base64Size(audioBytes) > ceiling - EnvelopeHeadroomBytes)
        {
            throw TooLarge(provider, audioBytes, ceiling);
        }
    }

    /// <summary>
    /// For providers that upload the audio as multipart, where the bytes are
    /// spent as-is.
    /// </summary>
    public static void CheckUpload(int audioBytes, TranscriptionProvider provider)
    {
        if (RequestCeilingBytes(provider) is not { } ceiling)
        {
            return;
        }
        if (audioBytes > ceiling - EnvelopeHeadroomBytes)
        {
            throw TooLarge(provider, audioBytes, ceiling);
        }
    }

    /// <summary>
    /// For the provider-specific duration caps, checked before encoding so a
    /// doomed recording is not even converted.
    /// </summary>
    public static void CheckDuration(TimeSpan duration, TranscriptionProvider provider)
    {
        if (DurationCeiling(provider) is not { } ceiling || duration <= ceiling)
        {
            return;
        }
        throw new TranscriptionException(
            TranscriptionErrorKind.BadRequest,
            $"This recording is {Minutes(duration)} long and {provider.DisplayName()} accepts {Minutes(ceiling)}. "
            + LimitAdvice);
    }

    /// <summary>
    /// Whether <paramref name="error"/> is one of the refusals above rather than
    /// the service rejecting the request. Dropping the Dictionary cannot make a
    /// recording shorter, so callers must not retry without vocabulary.
    /// </summary>
    public static bool IsLimit(TranscriptionException error)
    {
        ArgumentNullException.ThrowIfNull(error);
        return error.Kind == TranscriptionErrorKind.BadRequest
            && error.Detail is { } detail
            && detail.EndsWith(LimitAdvice, StringComparison.Ordinal);
    }

    internal static TranscriptionException UnsupportedMedia() =>
        new(TranscriptionErrorKind.BadRequest, "The service refused this recording's size or format. " + LimitAdvice);

    private static TranscriptionException TooLarge(TranscriptionProvider provider, int bytes, int ceiling) =>
        new(
            TranscriptionErrorKind.BadRequest,
            $"This recording is too large for {provider.DisplayName()} "
            + $"({Megabytes(bytes)} of audio against a {Megabytes(ceiling)} request limit). "
            + LimitAdvice);

    private static string Megabytes(int bytes) =>
        (bytes / 1_000_000.0).ToString("F0", CultureInfo.InvariantCulture) + " MB";

    private static string Minutes(TimeSpan duration)
    {
        var whole = (int)Math.Round(duration.TotalSeconds, MidpointRounding.AwayFromZero);
        return whole % 60 == 0
            ? $"{whole / 60} min"
            : $"{whole / 60} min {whole % 60}s";
    }
}
