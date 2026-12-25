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
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Presentation;

/// <summary>What a background notice is about.</summary>
public enum BackgroundTopic
{
    /// <summary>Queued dictations came back with words.</summary>
    Drained,
    /// <summary>Queued dictations are stuck behind something the user must fix.</summary>
    Blocked,
    /// <summary>The dictation a crash interrupted was transcribed at launch.</summary>
    Recovered,
    /// <summary>The dictation just delivered may be missing words.</summary>
    Partial,
}

/// <summary>
/// What the pill says about work that finished in the background: the retry
/// queue and crash recovery. With the macOS app's copy and timings. Without
/// these a bad key left rows on "Waiting to retry" with nothing ever saying
/// why, and a recovered dictation appeared in History unannounced.
/// </summary>
public static class BackgroundNotices
{
    private static readonly TimeSpan Notice = TimeSpan.FromSeconds(4);
    private static readonly TimeSpan LongNotice = TimeSpan.FromSeconds(5);

    /// <summary>A drain recovered <paramref name="count"/> dictations.</summary>
    public static PillContent Drained(int count) => new(
        PillKind.Success,
        count == 1 ? "Your queued dictation is ready — it's in History" : $"{count} queued dictations are ready — they're in History",
        Notice);

    /// <summary>A drain stopped at <paramref name="wall"/>; the rows wait for the user to lift it.</summary>
    public static PillContent Blocked(TranscriptionErrorKind wall) => new(
        PillKind.Notice,
        wall switch
        {
            TranscriptionErrorKind.Auth => "Queued dictations are waiting — fix your API key in Settings",
            TranscriptionErrorKind.ModelUnavailable => "Queued dictations can't reach the transcription model — check Settings",
            _ => "Daily quota reached — queued dictations will retry tomorrow",
        },
        LongNotice);

    /// <summary>Crash recovery transcribed the last dictation.</summary>
    /// <param name="isPartial">The model stopped before the end of the audio.</param>
    public static PillContent Recovered(bool isPartial) => isPartial
        ? new(PillKind.Notice, "Recovered your last dictation, but some words may be missing — it's in History", LongNotice)
        : new(PillKind.Success, "Recovered your last dictation — it's in History", Notice);

    /// <summary>The last dictation's text may be missing words.</summary>
    /// <param name="why">What lost them.</param>
    public static PillContent WordsMissing(MissingWords why) => new(
        PillKind.Notice,
        why == MissingWords.MicrophoneDroppedOut
            ? "The mic dropped out for a moment — check the text"
            : "Some words may be missing — the recording is in History",
        LongNotice);
}

/// <summary>
/// Holds a background notice while a dictation is on the pill: it must not
/// cover the meter or the dictation's own result. The newest one wins, and a
/// held "blocked" notice is dropped once a transcription succeeds, because by
/// then it is no longer true. Owner-thread only.
/// </summary>
public sealed class HeldBackgroundNotice
{
    private (BackgroundTopic Topic, PillContent Content)? _held;

    /// <summary>The notice to show now, or null when it is held for <see cref="TakeHeld"/>.</summary>
    /// <param name="topic">What it is about.</param>
    /// <param name="content">What it says.</param>
    /// <param name="pillIsFree">Nothing of the user's own dictation is on the pill.</param>
    public PillContent? Offer(BackgroundTopic topic, PillContent content, bool pillIsFree)
    {
        if (pillIsFree)
        {
            _held = null;
            return content;
        }
        _held = (topic, content);
        return null;
    }

    /// <summary>A request came back with words: a held "blocked" notice is stale.</summary>
    public void TranscriptionSucceeded()
    {
        if (_held is { Topic: BackgroundTopic.Blocked })
        {
            _held = null;
        }
    }

    /// <summary>The held notice, once the pill is free, or null.</summary>
    public PillContent? TakeHeld()
    {
        var held = _held?.Content;
        _held = null;
        return held;
    }
}
