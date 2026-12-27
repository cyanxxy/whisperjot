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

using Microsoft.Extensions.Logging;

namespace WhisperJot.Core.Transcription;

/// <summary>The in-dictation retry rules every service shares, so they cannot drift per service.</summary>
internal static class TranscriptionRetry
{
    /// <summary>The pause before the one silent retry.</summary>
    public static readonly TimeSpan SilentRetryDelay = TimeSpan.FromMilliseconds(500);

    /// <summary>Below this an empty answer is a blip, not a dropped transcript, and is not re-sent.</summary>
    public static readonly TimeSpan SecondChanceMinimum = TimeSpan.FromSeconds(0.5);

    /// <summary>
    /// One silent retry for the transient classes (network, timeout): the audio
    /// is safe on disk, so a second attempt costs nothing but a moment.
    /// </summary>
    public static async Task<EngineTranscript> WithSilentRetryAsync(
        Func<CancellationToken, Task<EngineTranscript>> send,
        string label,
        TimeProvider time,
        ILogger logger,
        CancellationToken cancellationToken)
    {
        try
        {
            return await send(cancellationToken).ConfigureAwait(false);
        }
        catch (TranscriptionException e) when (e.Kind is TranscriptionErrorKind.Network or TranscriptionErrorKind.Timeout or TranscriptionErrorKind.LocalModel)
        {
            TranscriptionLog.RetryingAfter(logger, label, e.Kind);
            await Task.Delay(SilentRetryDelay, time, cancellationToken).ConfigureAwait(false);
            return await send(cancellationToken).ConfigureAwait(false);
        }
    }

    /// <summary>
    /// The primary request plus the F9a second chance; returns the trimmed
    /// transcript. An empty answer on real audio is sometimes model
    /// nondeterminism, so it is re-sent once. ONLY a successful empty answer is
    /// <see cref="TranscriptionErrorKind.EmptyTranscript"/>: a re-send that throws
    /// (offline, timeout, auth, 429) is reported as exactly that, because folding
    /// it into "empty" once sent an offline dictation down the silence path
    /// instead of the retry queue.
    /// </summary>
    /// <param name="duration">How long the recording is.</param>
    /// <param name="primary">The first request.</param>
    /// <param name="resend">The second one, or null for a model that would only repeat itself.</param>
    /// <param name="isPlausible">
    /// Whether the user could have said it. Words they cannot have said are asked
    /// about again like no words at all, and never inserted: the recording is
    /// what is kept.
    /// </param>
    /// <param name="logger">Where log lines go.</param>
    /// <param name="cancellationToken">Cancels the requests.</param>
    public static async Task<EngineTranscript> WithSecondChanceAsync(
        TimeSpan duration,
        Func<CancellationToken, Task<EngineTranscript>> primary,
        Func<CancellationToken, Task<EngineTranscript>>? resend,
        Func<string, bool> isPlausible,
        ILogger logger,
        CancellationToken cancellationToken)
    {
        bool Answers(string text) => text.Length > 0 && isPlausible(text);

        var heard = await primary(cancellationToken).ConfigureAwait(false);
        var text = heard.Text.Trim();
        var rejected = text.Length > 0 && !isPlausible(text);
        if ((text.Length == 0 || rejected) && duration >= SecondChanceMinimum && resend is not null)
        {
            TranscriptionLog.SecondChance(
                logger, text.Length == 0 ? "Empty transcript" : "A transcript in no language the user speaks", duration.TotalSeconds);
            heard = await resend(cancellationToken).ConfigureAwait(false);
            text = heard.Text.Trim();
        }
        // The coordinator tells silence from a dropped transcript by audio energy.
        return Answers(text) ? heard with { Text = text }
            : throw new TranscriptionException(TranscriptionErrorKind.EmptyTranscript)
            {
                HasSpeechEvidence = rejected || text.Length > 0,
            };
    }
}
