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

using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.History;

/// <summary>
/// What a failed re-send means for the retry queue. The single classifier both
/// the queue and crash recovery use, pinned by shared/vectors/retry-disposition.json.
/// </summary>
[System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1034:Nested types should not be visible",
    Justification = "A closed hierarchy (C#'s discriminated-union idiom, mirroring the Swift enum): RetryDisposition.X reads as a case, and the cases' plain names would collide at namespace level.")]
public abstract record RetryDisposition
{
    private RetryDisposition()
    {
    }

    /// <summary>Genuinely offline: stop the drain and touch nothing; every row would fail the same way.</summary>
    public sealed record Offline : RetryDisposition;

    /// <summary>Per-minute throttle: account-wide and self-clearing. Stop quietly.</summary>
    public sealed record Throttled : RetryDisposition;

    /// <summary>Account-wide wall (bad key, daily quota): stop, keep every row's promise, tell the user once.</summary>
    /// <param name="Error">The wall, for the notice.</param>
    /// <param name="Code">What a failed row carries.</param>
    public sealed record AccountWall(TranscriptionException Error, string Code) : RetryDisposition;

    /// <summary>
    /// Configuration-wide wall (model or endpoint): this row fails "model" and
    /// the drain stops; the rest wait for the user to change Settings.
    /// </summary>
    public sealed record ConfigWall(string Message) : RetryDisposition;

    /// <summary>Might work next time (5xx, timeout): count an attempt against this row and move on.</summary>
    public sealed record Transient(string Code) : RetryDisposition;

    /// <summary>Will never work as-is: fail the row; it stays manually retryable.</summary>
    public sealed record Permanent(string Code, string? Message) : RetryDisposition;

    /// <summary>
    /// Classifies <paramref name="error"/>. <paramref name="online"/> is the
    /// OS's view of the path: a transport error while it is down is offline,
    /// not a row-specific failure.
    /// </summary>
    public static RetryDisposition Classify(Exception error, bool online)
    {
        ArgumentNullException.ThrowIfNull(error);
        return error switch
        {
            TranscriptionException e => e.Kind switch
            {
                TranscriptionErrorKind.Offline => new Offline(),
                TranscriptionErrorKind.Network => online ? new Transient("network") : new Offline(),
                TranscriptionErrorKind.Timeout => online ? new Transient("timeout") : new Offline(),
                // The row's own failure whatever the path is doing.
                TranscriptionErrorKind.LocalModel => new Transient("local_model"),
                TranscriptionErrorKind.RateLimitedTransient => new Throttled(),
                TranscriptionErrorKind.Auth => new AccountWall(e, "auth"),
                TranscriptionErrorKind.AccountAction => new AccountWall(e, "account_action"),
                TranscriptionErrorKind.RetryManually => new Permanent("manual_retry", null),
                TranscriptionErrorKind.RateLimitedDaily => new AccountWall(e, "quota"),
                TranscriptionErrorKind.ModelUnavailable => new ConfigWall(e.Detail ?? $"model {e.Model} not accessible"),
                TranscriptionErrorKind.BadRequest => new Permanent("bad_request", e.Detail),
                TranscriptionErrorKind.EmptyTranscript => new Permanent("empty", null),
                TranscriptionErrorKind.SafetyBlocked => new Permanent("safety", null),
                TranscriptionErrorKind.NoSpeech => new Permanent("no_speech", null),
                _ => new Permanent("retry_unexpected", e.Kind.ToString()),
            },
            // A corrupt or empty recording (a crash at key-down): no re-send will
            // ever read it, so the row must not sit "waiting for network".
            InvalidDataException or EndOfStreamException => new Permanent("audio_unreadable", error.Message),
            // An HTTP stack timing out on its own surfaces as a cancellation the
            // caller did not ask for. Treat it as the timeout it is, so the row
            // keeps its promise instead of failing for good.
            OperationCanceledException => online ? new Transient("timeout") : new Offline(),
            _ => new Permanent("retry_unexpected", error.Message),
        };
    }
}
