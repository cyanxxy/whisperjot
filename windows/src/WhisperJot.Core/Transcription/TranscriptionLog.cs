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

using Microsoft.Extensions.Logging;

namespace WhisperJot.Core.Transcription;

/// <summary>
/// Transcription log lines. Privacy rule: transcripts, prompts, API keys and
/// service error details (which can quote the request) are never logged; only
/// lengths, codes, models and failure classes are.
/// </summary>
internal static partial class TranscriptionLog
{
    [LoggerMessage(EventId = 1100, Level = LogLevel.Error, Message = "{Label}: HTTP {Status} → {Kind}")]
    public static partial void HttpFailed(ILogger logger, string label, int status, TranscriptionErrorKind kind);

    [LoggerMessage(EventId = 1111, Level = LogLevel.Information, Message = "{Label}: HTTP {Status}, Retry-After {Seconds:F1}s — waiting once")]
    public static partial void WaitingForRetryAfter(ILogger logger, string label, int status, double seconds);

    [LoggerMessage(EventId = 1101, Level = LogLevel.Information, Message = "{Label}: retrying once after {Kind}")]
    public static partial void RetryingAfter(ILogger logger, string label, TranscriptionErrorKind kind);

    [LoggerMessage(EventId = 1102, Level = LogLevel.Warning, Message = "{Label} rejected the request with vocabulary — retrying without it")]
    public static partial void VocabularyRejected(ILogger logger, string label);

    [LoggerMessage(EventId = 1112, Level = LogLevel.Warning, Message = "{Label} rejected the request with screen vocabulary — retrying with dictionary only")]
    public static partial void ScreenVocabularyRejected(ILogger logger, string label);

    [LoggerMessage(EventId = 1103, Level = LogLevel.Information, Message = "Empty transcript on {Seconds:F1}s of audio — one re-send")]
    public static partial void EmptyTranscriptResend(ILogger logger, double seconds);

    [LoggerMessage(EventId = 1104, Level = LogLevel.Information, Message = "429 with a retry delay of {Seconds:F1}s — waiting once")]
    public static partial void WaitingForRetryDelay(ILogger logger, double seconds);

    [LoggerMessage(EventId = 1105, Level = LogLevel.Error, Message = "{Model}: interaction response not usable → {Kind}")]
    public static partial void InteractionNotUsable(ILogger logger, string model, TranscriptionErrorKind kind);

    [LoggerMessage(EventId = 1106, Level = LogLevel.Information, Message = "Encoded {Bytes} bytes of {MimeType} in {Milliseconds} ms")]
    public static partial void AudioEncoded(ILogger logger, int bytes, string mimeType, long milliseconds);

    [LoggerMessage(EventId = 1107, Level = LogLevel.Warning, Message = "Cleanup gate rejected the output ({Reason}, trip {Trips} in 24h) — inserting raw")]
    public static partial void CleanupRejected(ILogger logger, string reason, int trips);

    [LoggerMessage(EventId = 1108, Level = LogLevel.Information, Message = "Cleanup unavailable ({Kind}) — inserting raw")]
    public static partial void CleanupUnavailable(ILogger logger, TranscriptionErrorKind kind);

    [LoggerMessage(EventId = 1109, Level = LogLevel.Warning, Message = "Cleanup unreliable (3 gate trips in 24h) — tone pass turned off; smart transcription unaffected")]
    public static partial void CleanupAutoDegraded(ILogger logger);

    [LoggerMessage(EventId = 1110, Level = LogLevel.Information, Message = "Interactions continuation ran out of deadline after {Rounds} round(s) — keeping what arrived")]
    public static partial void InteractionContinuationDeadline(ILogger logger, int rounds);
}
