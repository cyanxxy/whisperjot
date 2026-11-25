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

namespace WhisperJot.Core.History;

/// <summary>One History row: the index's copy of a session's meta.json.</summary>
/// <param name="Id">The session id.</param>
/// <param name="Folder">The session folder (absolute).</param>
/// <param name="StartedAt">When the hotkey went down.</param>
/// <param name="Status">Where the session is.</param>
/// <param name="TargetAppName">The app dictated into, for display.</param>
/// <param name="TargetProcessName">The app's executable name.</param>
/// <param name="DurationSeconds">Audio length.</param>
/// <param name="RawTranscript">What the service heard.</param>
/// <param name="CleanedTranscript">What was inserted, or the user's correction.</param>
/// <param name="ErrorCode">Stable failure code.</param>
/// <param name="ErrorMessage">Human-relevant failure detail.</param>
/// <param name="PipelineSeconds">Key-up to terminal-state latency.</param>
public sealed record DictationRecord(
    string Id,
    string Folder,
    DateTimeOffset StartedAt,
    SessionStatus Status,
    string? TargetAppName,
    string? TargetProcessName,
    double? DurationSeconds,
    string? RawTranscript,
    string? CleanedTranscript,
    string? ErrorCode,
    string? ErrorMessage,
    double? PipelineSeconds)
{
    /// <summary>The text History shows: the cleaned transcript, else the raw one.</summary>
    public string DisplayText => CleanedTranscript ?? RawTranscript ?? "";

    /// <summary>Whether words may be missing from the transcript (<see cref="SessionMeta.IsPartial"/>).</summary>
    public bool IsPartial => RawTranscript is not null && ErrorCode == SessionMeta.PartialTranscriptCode;

    /// <summary>The index row for <paramref name="meta"/> stored in <paramref name="folder"/>.</summary>
    public static DictationRecord From(SessionMeta meta, string folder) => new(
        Id: RecordId(meta.Id),
        Folder: Path.GetFullPath(folder),
        StartedAt: meta.StartedAt,
        Status: meta.Status,
        TargetAppName: meta.TargetAppName,
        TargetProcessName: meta.TargetProcessName,
        DurationSeconds: meta.AudioDurationSeconds,
        RawTranscript: meta.RawTranscript,
        CleanedTranscript: meta.CleanedTranscript,
        ErrorCode: meta.ErrorCode,
        ErrorMessage: meta.ErrorMessage,
        PipelineSeconds: meta.PipelineSeconds);

    /// <summary>The row id for a session id.</summary>
    public static string RecordId(Guid sessionId) => sessionId.ToString("D", CultureInfo.InvariantCulture);
}

/// <summary>The stable names <see cref="SessionStatus"/> is stored under, in meta.json and the index.</summary>
public static class SessionStatusIds
{
    private static readonly (SessionStatus Status, string Id)[] Table =
    [
        (SessionStatus.Recording, "recording"),
        (SessionStatus.Recorded, "recorded"),
        (SessionStatus.Transcribing, "transcribing"),
        (SessionStatus.Inserted, "inserted"),
        (SessionStatus.CopiedToClipboard, "copiedToClipboard"),
        (SessionStatus.AwaitingChip, "awaitingChip"),
        (SessionStatus.HeldSecure, "heldSecure"),
        (SessionStatus.QueuedForRetry, "queuedForRetry"),
        (SessionStatus.Recovered, "recovered"),
        (SessionStatus.Silent, "silent"),
        (SessionStatus.Cancelled, "cancelled"),
        (SessionStatus.Failed, "failed"),
    ];

    /// <summary>The stored name of <paramref name="status"/>.</summary>
    public static string StableId(this SessionStatus status)
    {
        foreach (var (candidate, id) in Table)
        {
            if (candidate == status)
            {
                return id;
            }
        }
        throw new ArgumentOutOfRangeException(nameof(status), status, null);
    }

    /// <summary>Parses a stored name; false for one this build does not know.</summary>
    public static bool TryParse(string? id, out SessionStatus status)
    {
        foreach (var (candidate, name) in Table)
        {
            if (string.Equals(name, id, StringComparison.Ordinal))
            {
                status = candidate;
                return true;
            }
        }
        status = default;
        return false;
    }
}
