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
using Microsoft.UI.Xaml;
using WhisperJot.Core.History;
using WhisperJot.Core.Presentation;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Transcription;

namespace WhisperJot.App.Pages;

/// <summary>One History row as the list shows it.</summary>
public sealed partial class HistoryRow
{
    /// <summary>Builds the row; reads the disk (does the audio still exist), so call it off the UI thread.</summary>
    /// <param name="record">The dictation.</param>
    /// <param name="day">The day to head the row with, or empty when the row above already does.</param>
    /// <param name="now">Now, in local time.</param>
    /// <param name="chosen">The service chosen now.</param>
    internal HistoryRow(DictationRecord record, string day, DateTimeOffset now, TranscriptionSelection chosen)
    {
        Selection = chosen;
        Record = record;
        Id = record.Id;
        Day = day;
        DayVisibility = Shown(day.Length > 0);
        Text = record.DisplayText.Length > 0 ? record.DisplayText : "(no transcript yet)";
        HasText = record.DisplayText.Length > 0;
        Meta = HistoryRowPresenter.Meta(record, record.StartedAt.ToLocalTime(), CultureInfo.CurrentCulture);
        // Only a row still waiting says which service for; the rest need no second read.
        var meta = record.Status is SessionStatus.QueuedForRetry or SessionStatus.Failed
            ? SessionMetaFile.TryRead(record.Folder)
            : null;
        var view = HistoryRowPresenter.For(record, FileLayout.HasAudio(record.Folder), now, meta, chosen);
        Status = view.Status;
        NewsVisibility = Shown(Status.Length > 0 && !view.IsProblem);
        ProblemVisibility = Shown(Status.Length > 0 && view.IsProblem);
        Detail = view.Detail;
        DetailVisibility = Shown(Detail.Length > 0);
        CanRetry = view.CanRetry;
    }

    internal DictationRecord Record { get; }

    private TranscriptionSelection Selection { get; }

    internal bool Matches(TranscriptionSelection chosen) => Selection.SameDestination(chosen);

    public string Id { get; }

    public string Day { get; }

    public Visibility DayVisibility { get; }

    public string Text { get; }

    public bool HasText { get; }

    public string Meta { get; }

    public string Status { get; }

    public Visibility NewsVisibility { get; }

    public Visibility ProblemVisibility { get; }

    public string Detail { get; }

    public Visibility DetailVisibility { get; }

    public bool CanRetry { get; }

    /// <summary>What a screen reader calls the row.</summary>
    public override string ToString() => Text;

    /// <summary>Whether <paramref name="other"/> would look and act the same, so this row can stay on screen.</summary>
    internal bool ReadsAs(HistoryRow other) =>
        Record == other.Record && Day == other.Day && Status == other.Status && Detail == other.Detail
        && CanRetry == other.CanRetry && Matches(other.Selection);

    private static Visibility Shown(bool shown) => shown ? Visibility.Visible : Visibility.Collapsed;
}
