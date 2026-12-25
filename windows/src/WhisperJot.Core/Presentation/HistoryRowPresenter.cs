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
using WhisperJot.Core.History;
using WhisperJot.Core.Settings;

namespace WhisperJot.Core.Presentation;

/// <summary>How one History row reads.</summary>
/// <param name="Status">The status line, or empty for a dictation that simply went in.</param>
/// <param name="Detail">The service's own account of a failure, or empty.</param>
/// <param name="CanRetry">Whether Retry has something to work with.</param>
/// <param name="IsProblem">Whether the status is a failure, rather than news like "Copied to the clipboard".</param>
public sealed record HistoryRowView(string Status, string Detail, bool CanRetry, bool IsProblem);

/// <summary>
/// The status line and Retry button for a History row, with the macOS app's
/// words. Every status says what happened in plain words; the code-behind used
/// to label recovered, held and copied rows with nothing, and called a crash
/// interruption "waiting to retry" although nothing retries it on its own.
/// </summary>
public static class HistoryRowPresenter
{
    /// <summary>How long "Ready to paste" stays true: the clipboard moves on.</summary>
    public static readonly TimeSpan ReadyToPasteWindow = TimeSpan.FromMinutes(5);

    /// <summary>Only a queued recording for the selected service will automatically retry on reconnect.</summary>
    public static string OfflineNotice(RetryOutcome outcome) => outcome switch
    {
        RetryOutcome.QueuedForNetwork => "Offline. This recording will retry when you're back online.",
        RetryOutcome.WaitingForOriginalService => "Offline. Switch back to the original service or press Retry when online.",
        RetryOutcome.Offline => "Offline. Your text is unchanged. Press Retry when online.",
        _ => throw new ArgumentOutOfRangeException(nameof(outcome)),
    };

    /// <summary>The row for <paramref name="record"/>.</summary>
    /// <param name="record">The History row.</param>
    /// <param name="audioExists">Whether its recording is still on disk.</param>
    /// <param name="now">For the age of a "ready to paste" row.</param>
    /// <param name="madeFor">The service the recording was made for (<see cref="SessionMeta.Provider"/>), if known.</param>
    /// <param name="chosen">The service chosen now.</param>
    public static HistoryRowView For(
        DictationRecord record, bool audioExists, DateTimeOffset now, string? madeFor = null,
        TranscriptionProvider chosen = TranscriptionProvider.Gemini)
    {
        ArgumentNullException.ThrowIfNull(record);
        if (RetriesItself(record) && TranscriptionProviderInfo.TryParse(madeFor, out var service) && service != chosen)
        {
            return new HistoryRowView(
                $"Waiting for {service.DisplayName()} — Retry to use {chosen.DisplayName()}", Detail: "", audioExists, IsProblem: false);
        }
        // Retry needs something to work with: the audio to transcribe again, or
        // a transcript to clean up again. Neither is a dead-end button.
        var canRetry = audioExists || record.RawTranscript is not null;
        return new HistoryRowView(
            StatusLine(record, audioExists, now), Detail(record), canRetry, IsProblem: record.Status == SessionStatus.Failed);
    }

    /// <summary>Whether the retry queue picks this row up on its own once what it waits for is there.</summary>
    private static bool RetriesItself(DictationRecord record) => record.Status switch
    {
        SessionStatus.QueuedForRetry => record.ErrorCode != RecoveryTriage.RecoveredCode,
        SessionStatus.Failed => record.ErrorCode is "auth" or "quota",
        _ => false,
    };

    /// <summary>The day a row is listed under.</summary>
    /// <param name="started">When the dictation started, in local time.</param>
    /// <param name="now">Now, in local time.</param>
    /// <param name="culture">For the date of an older day.</param>
    public static string Day(DateTimeOffset started, DateTimeOffset now, CultureInfo culture) =>
        (now.Date - started.Date).Days switch
        {
            0 => "Today",
            1 => "Yesterday",
            _ => started.ToString("D", culture),
        };

    /// <summary>When, where and how long, under the words: "14:05 · Slack · 12s".</summary>
    /// <param name="record">The History row.</param>
    /// <param name="started">When the dictation started, in local time.</param>
    /// <param name="culture">For the time.</param>
    public static string Meta(DictationRecord record, DateTimeOffset started, CultureInfo culture)
    {
        ArgumentNullException.ThrowIfNull(record);
        var parts = new List<string> { started.ToString("t", culture) };
        if (record.TargetAppName is { Length: > 0 } app)
        {
            parts.Add(app);
        }
        if (record.DurationSeconds is { } seconds)
        {
            parts.Add(string.Create(CultureInfo.InvariantCulture, $"{Math.Max(1, Math.Round(seconds)):0}s"));
        }
        return string.Join(" · ", parts);
    }

    /// <summary>What an empty list says: a search with no match must not read as a History with nothing in it.</summary>
    /// <param name="query">The search, trimmed; empty for none.</param>
    /// <param name="dictationKey">The dictation key's name.</param>
    public static string Empty(string query, string dictationKey)
    {
        ArgumentNullException.ThrowIfNull(query);
        return query.Length > 0
            ? $"No dictations match “{query}”."
            : $"Nothing here yet. Hold {dictationKey} and say hello.";
    }

    /// <summary>
    /// The failure in its own words ("accepts 10 min — switch provider in
    /// Settings"), which the status line only summarises. Failed rows only: an
    /// earlier failure's message stays in the details of a row that has since
    /// been queued or recovered.
    /// </summary>
    private static string Detail(DictationRecord record) =>
        record.Status == SessionStatus.Failed ? record.ErrorMessage ?? "" : "";

    private static string StatusLine(DictationRecord record, bool audioExists, DateTimeOffset now)
    {
        var status = Status(record, audioExists, now);
        return (record.IsPartial, status.Length) switch
        {
            (false, _) => status,
            (true, 0) => "Some words may be missing",
            _ => $"{status} — some words may be missing",
        };
    }

    private static string Status(DictationRecord record, bool audioExists, DateTimeOffset now) => record.Status switch
    {
        SessionStatus.Inserted => "",
        SessionStatus.CopiedToClipboard => "Copied to the clipboard",
        SessionStatus.AwaitingChip => now - record.StartedAt < ReadyToPasteWindow ? "Ready to paste" : "Wasn't pasted",
        SessionStatus.Recovered => "Recovered — use Copy to grab the text",
        SessionStatus.HeldSecure => "Kept — a password field blocked insertion",
        // Older crash interruptions are never sent on their own (RecoveryScanner).
        SessionStatus.QueuedForRetry when record.ErrorCode == "recovered" => "Recovered recording — Retry to transcribe it",
        SessionStatus.QueuedForRetry => "Waiting for network — retries automatically",
        // Only claim the audio is kept when it is.
        SessionStatus.Cancelled => audioExists
            ? "Cancelled recording — audio kept"
            : "Cancelled recording — audio deleted by your retention setting",
        SessionStatus.Failed => Failure(record),
        SessionStatus.Silent => "No speech detected",
        _ => "Not transcribed yet",
    };

    private static string Failure(DictationRecord record) => record.ErrorCode switch
    {
        "audio_purged" => "Audio was deleted by your retention setting",
        "no_speech" => "No speech heard — Retry to transcribe it anyway",
        "empty" => "The model heard no words — Retry to ask again",
        "tooNoisy" => "Too noisy — no speech heard",
        "bad_request" => "Couldn't process this one",
        "model" => "Model not available — see Settings",
        "auth" => "API key was rejected — retries once you fix it in Settings",
        "quota" => "Daily quota reached — retries automatically tomorrow",
        "retry_exhausted" => "Couldn't transcribe after several tries — Retry to try again",
        "audio_unreadable" => "This recording's audio couldn't be read",
        _ => "Transcription failed",
    };
}
