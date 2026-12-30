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

using WhisperJot.Core.Session;

namespace WhisperJot.Core.Transcription;

/// <summary>
/// The failure classes the rest of the app branches on. The retry queue keys
/// "keep queued" versus "mark failed" off these, so every engine must map its
/// HTTP errors into exactly one of them.
/// </summary>
public enum TranscriptionErrorKind
{
    /// <summary>No network path at all.</summary>
    Offline,
    /// <summary>Transport failure or server error; transient.</summary>
    Network,
    /// <summary>Permanent request failure (400); retrying is pointless.</summary>
    BadRequest,
    /// <summary>The key itself was rejected.</summary>
    Auth,
    /// <summary>The key is fine but this model is gated, renamed or unknown. "Fix your key" would be wrong advice.</summary>
    ModelUnavailable,
    /// <summary>A real daily or hard quota.</summary>
    RateLimitedDaily,
    /// <summary>A per-minute throttle; clears on its own.</summary>
    RateLimitedTransient,
    /// <summary>The account requires attention, such as a billing or project restriction.</summary>
    AccountAction,
    /// <summary>Automatic resends are not authorized.</summary>
    RetryManually,
    /// <summary>The overall deadline passed.</summary>
    Timeout,
    /// <summary>
    /// An on-device model failed: a load, the compute device, a run that never
    /// answered. Not <see cref="Network"/> or <see cref="Timeout"/>: with the
    /// machine offline those park a recording to wait for a network this
    /// model never uses.
    /// </summary>
    LocalModel,
    /// <summary>The service answered with no text.</summary>
    EmptyTranscript,
    /// <summary>The service refused on safety grounds.</summary>
    SafetyBlocked,
    /// <summary>The speech detector heard nobody, so no service was asked.</summary>
    NoSpeech,
}

/// <summary>A transcription failure the failure matrix knows how to present.</summary>
public sealed class TranscriptionException : Exception
{
    /// <summary>Creates the exception.</summary>
    /// <param name="kind">The failure class.</param>
    /// <param name="detail">
    /// The service's own message, or a short code. May quote the request, so it
    /// is only ever logged as private.
    /// </param>
    /// <param name="model">The model involved, for <see cref="TranscriptionErrorKind.ModelUnavailable"/>.</param>
    /// <param name="innerException">The transport error, if any.</param>
    public TranscriptionException(
        TranscriptionErrorKind kind, string? detail = null, string? model = null, Exception? innerException = null)
        : base(DescribeKind(kind), innerException)
    {
        Kind = kind;
        Detail = detail;
        Model = model;
    }

    /// <summary>Creates a generic network failure.</summary>
    public TranscriptionException()
        : this(TranscriptionErrorKind.Network)
    {
    }

    /// <summary>Creates a network failure with a detail.</summary>
    public TranscriptionException(string message)
        : this(TranscriptionErrorKind.Network, message)
    {
    }

    /// <summary>Creates a network failure with a detail and cause.</summary>
    public TranscriptionException(string message, Exception innerException)
        : this(TranscriptionErrorKind.Network, message, innerException: innerException)
    {
    }

    /// <summary>The failure class.</summary>
    public TranscriptionErrorKind Kind { get; }

    /// <summary>The earliest time the service permits a retry, independent of the current attempt's budget.</summary>
    public DateTimeOffset? RetryNotBefore { get; init; }

    /// <summary>Speech detection or rejected words rule out treating this empty result as silence.</summary>
    internal bool HasSpeechEvidence { get; init; }

    /// <summary>The service's message or a short code; private.</summary>
    public string? Detail { get; }

    /// <summary>The model the error is about, when the kind is <see cref="TranscriptionErrorKind.ModelUnavailable"/>.</summary>
    public string? Model { get; }

    private static string DescribeKind(TranscriptionErrorKind kind) => $"Transcription failed: {kind}.";
}

/// <summary>How a transcription failure is recorded and shown.</summary>
/// <param name="Failure">The failure the state machine ends in.</param>
/// <param name="ErrorCode">The stable code written to meta.json; the retry queue and History key off it.</param>
/// <param name="Detail">Human-relevant detail for History, if any.</param>
public sealed record FailureMapping(DictationFailure Failure, string ErrorCode, string? Detail)
{
    /// <summary>
    /// Maps any exception from a transcription service. Pinned by
    /// shared/vectors/failure-mapping.json against the macOS coordinator.
    /// </summary>
    public static FailureMapping From(Exception error) => error switch
    {
        TranscriptionException e => e.Kind switch
        {
            TranscriptionErrorKind.Offline => new(DictationFailure.Network, "offline", null),
            TranscriptionErrorKind.BadRequest => new(DictationFailure.BadRequest, "bad_request", e.Detail),
            TranscriptionErrorKind.ModelUnavailable =>
                new(DictationFailure.ModelAccess, "model", e.Detail ?? $"model {e.Model} not accessible"),
            TranscriptionErrorKind.Network => new(DictationFailure.Network, "network", null),
            TranscriptionErrorKind.Auth => new(DictationFailure.Auth, "auth", null),
            TranscriptionErrorKind.RateLimitedDaily => new(DictationFailure.QuotaExhausted, "quota", null),
            TranscriptionErrorKind.RateLimitedTransient => new(DictationFailure.RateLimited,
                e.RetryNotBefore is null ? "rate_limit" : "retry_after", e.RetryNotBefore is null ? null : e.Detail),
            TranscriptionErrorKind.AccountAction => new(DictationFailure.QuotaExhausted, "account_action", e.Detail),
            TranscriptionErrorKind.RetryManually => new(DictationFailure.BadRequest, "manual_retry", null),
            TranscriptionErrorKind.Timeout => new(DictationFailure.Timeout, "timeout", null),
            TranscriptionErrorKind.LocalModel => new(DictationFailure.LocalModel, "local_model", e.Detail),
            TranscriptionErrorKind.EmptyTranscript => new(DictationFailure.Validation, "empty", null),
            TranscriptionErrorKind.SafetyBlocked => new(DictationFailure.SafetyBlocked, "safety", null),
            TranscriptionErrorKind.NoSpeech => new(DictationFailure.Validation, "no_speech", null),
            _ => new(DictationFailure.Network, "unknown", null),
        },
        _ => new(DictationFailure.Network, "unknown", null),
    };
}
