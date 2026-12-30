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

using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Session;

/// <summary>Where the user was dictating into when the session began.</summary>
/// <param name="TargetProcessName">
/// The foreground executable, without extension and lower-cased ("outlook",
/// "code"). It keys the tone map and the per-app insertion quirks.
/// </param>
/// <param name="TargetAppName">A display name for History.</param>
/// <param name="TargetProcessId">The foreground process, for "did focus move?" checks.</param>
/// <param name="ScreenTerms">
/// Vocabulary hints read from the target window when the user opted in.
/// Gathered while they speak and never persisted, so a retry or a recovery
/// transcribes without them.
/// </param>
public sealed record DictationContext(
    string? TargetProcessName = null,
    string? TargetAppName = null,
    int? TargetProcessId = null,
    IReadOnlyList<string>? ScreenTerms = null)
{
    /// <summary>The destination authorized before speech detection or file I/O.</summary>
    public TranscriptionProvider? Provider { get; init; }

    /// <summary>Resolved settings for this request, including the permitted tone destination.</summary>
    public TranscriptionSelection? Selection { get; init; }

    /// <summary>No target known (recovery, retry from History).</summary>
    public static DictationContext Empty { get; } = new();

    /// <summary>The screen hints, never null.</summary>
    public IReadOnlyList<string> Terms => ScreenTerms ?? [];

    /// <summary>
    /// The words go to the clipboard, never typed: the recording was ended by
    /// the PC locking or sleeping, and whatever is in front once the words are
    /// ready (after an unlock) is not where the user was dictating.
    /// </summary>
    public bool CopyOnly { get; init; }

    /// <summary>
    /// The user pressed Retry on this recording. What comes back is never
    /// refused for the language it is in: they asked, and they will read it.
    /// </summary>
    public bool WasAskedForAgain { get; init; }

    /// <summary>Whether an answer could be what the user said (<see cref="SpokenLanguages.CouldHaveWritten"/>).</summary>
    internal bool Accepts(string text, SpokenLanguages languages) => WasAskedForAgain || languages.CouldHaveWritten(text);
}

/// <summary>A finished transcription.</summary>
/// <param name="RawTranscript">What the service heard, word for word.</param>
/// <param name="CleanedTranscript">What gets inserted, after the tone pass and the Dictionary.</param>
/// <param name="ModelId">Recorded in History as the model that produced the text.</param>
/// <param name="IsPartial">
/// The model stopped before the end of the audio, so words may be missing. The
/// text is still worth having; the recording must be kept with it.
/// </param>
public sealed record TranscriptionResult(string RawTranscript, string CleanedTranscript, string ModelId, bool IsPartial = false);

/// <summary>Turns a recording on disk into text.</summary>
public interface ITranscriptionService
{
    /// <summary>
    /// Transcribes the session's PCM master (16 kHz mono s16le). Throws
    /// <see cref="Transcription.TranscriptionException"/> for every failure the
    /// failure matrix knows; anything else is a bug and maps to a network failure.
    /// </summary>
    Task<TranscriptionResult> TranscribeAsync(
        string pcmPath, TimeSpan duration, DictationContext context, CancellationToken cancellationToken);
}

/// <summary>How the insertion ladder ended.</summary>
public enum InsertionOutcome
{
    /// <summary>The text landed at the cursor.</summary>
    Inserted,
    /// <summary>The foreground window changed mid-flight; never blind-paste.</summary>
    FrontmostChanged,
    /// <summary>The ladder ran out; the text is on the clipboard with a hint.</summary>
    FellBackToClipboard,
    /// <summary>A password field had focus; the text stays in History only, never on the clipboard.</summary>
    BlockedSecureField,
}

/// <summary>Puts text at the cursor of the app the user was dictating into.</summary>
public interface ITextInserter
{
    /// <summary>Runs the insertion ladder for <paramref name="text"/>.</summary>
    Task<InsertionOutcome> InsertAsync(string text, DictationContext context, CancellationToken cancellationToken);
}
