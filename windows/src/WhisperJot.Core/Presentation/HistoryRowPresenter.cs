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
using WhisperJot.Core.Transcription;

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
    /// <summary>The selection may have changed since Retry started. Leave eligibility to the refreshed row.</summary>
    public static string OfflineNotice(RetryOutcome outcome) => outcome switch
    {
        RetryOutcome.QueuedForNetwork => "Offline. This recording is queued.",
        RetryOutcome.WaitingForOriginalService => "Offline. Press Retry when online to use the current selection.",
        RetryOutcome.Offline => "Offline. Your text is unchanged. Press Retry when online.",
        _ => throw new ArgumentOutOfRangeException(nameof(outcome)),
    };

    /// <summary>The row for <paramref name="record"/>.</summary>
    /// <param name="record">The History row.</param>
    /// <param name="audioExists">Whether its recording is still on disk.</param>
    /// <param name="now">The presentation time.</param>
    /// <param name="meta">The current file for a waiting row, when readable.</param>
    /// <param name="chosen">The selection manual Retry would use.</param>
    public static HistoryRowView For(
        DictationRecord record, bool? audioExists, DateTimeOffset now, SessionMeta? meta = null,
        TranscriptionSelection? chosen = null)
    {
        ArgumentNullException.ThrowIfNull(record);
        var canRetry = audioExists == true;
        var problem = record.Status == SessionStatus.Failed;
        string status;
        if (!canRetry && record.Status is SessionStatus.QueuedForRetry or SessionStatus.Failed)
        {
            status = "Audio unavailable";
        }
        else if (record.Status == SessionStatus.QueuedForRetry && record.ErrorCode != RecoveryTriage.RecoveredCode
            || problem && record.ErrorCode is "auth" or "quota" or "retry_after")
        {
            status = Waiting(record, meta, chosen, now);
        }
        else
        {
            status = Status(record, audioExists);
        }
        if (record.IsPartial || (record.RawTranscript is not null
            && (record.ErrorCode is "audio_gap" or "disk_write" or "engine_died" || meta?.HasCaptureLoss == true)))
        {
            status = status.Length == 0 ? "Some words may be missing" : $"{status} — some words may be missing";
        }
        return new HistoryRowView(status, Detail(record), canRetry, problem);
    }

    private static string Waiting(DictationRecord record, SessionMeta? meta, TranscriptionSelection? chosen, DateTimeOffset now)
    {
        if (meta is null || chosen is null || DictationRecord.RecordId(meta.Id) != record.Id
            || meta.Status != record.Status || meta.ErrorCode != record.ErrorCode)
        {
            return "Recording details unavailable";
        }
        if (meta.RawTranscript is not null)
        {
            return "Transcript saved — use Copy to grab the text";
        }
        if (meta.RetryAttempts >= RetryQueue.MaxAttempts
            || meta.FirstRetryAt is { } first && now - first >= RetryQueue.RetryWindow)
        {
            return "Automatic retries stopped — press Retry to try again";
        }
        if (!meta.MayGoTo(chosen))
        {
            if (!meta.MayGoTo(chosen.Provider))
            {
                var reason = TranscriptionProviderInfo.TryParse(meta.Provider, out var service)
                    ? $"Waiting for {service.DisplayName()}" : "Original service unavailable";
                return $"{reason} — Retry to use {chosen.Provider.DisplayName()}";
            }
            var target = meta.RequestedModel is { } model && model != chosen.RequestedModel ? model : "the original endpoint";
            return $"Waiting for {target} — Retry to use the current selection";
        }
        if (meta.RetryNotBefore is { } earliest && earliest > now)
        {
            return $"Retry eligible from {earliest.ToLocalTime():G}";
        }
        return record.ErrorCode switch
        {
            "auth" => "API key was rejected — retries once you fix it in Settings",
            "quota" => "Daily quota reached — retries after the quota resets",
            "retry_after" or "waiting_model" => "Queued — retries automatically",
            _ => "Waiting for network — retries automatically",
        };
    }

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

    private static string Status(DictationRecord record, bool? audioExists) => record.Status switch
    {
        SessionStatus.Inserted => "",
        SessionStatus.CopiedToClipboard => "Copied to the clipboard",
        SessionStatus.AwaitingChip => "Wasn't pasted",
        SessionStatus.Recovered => "Recovered — use Copy to grab the text",
        SessionStatus.HeldSecure => "Kept — a password field blocked insertion",
        // Older crash interruptions are never sent on their own (RecoveryScanner).
        SessionStatus.QueuedForRetry => "Recovered recording — Retry to transcribe it",
        // Only claim the audio is kept when it is.
        SessionStatus.Cancelled when audioExists is null => "Cancelled recording — audio unavailable",
        SessionStatus.Cancelled => audioExists == true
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
        "account_action" => "Check account access or credits, then press Retry",
        "manual_retry" => "Check your service settings, then press Retry",
        "retry_exhausted" => "Couldn't transcribe after several tries — Retry to try again",
        "audio_unreadable" => "This recording's audio couldn't be read",
        _ => "Transcription failed",
    };
}
