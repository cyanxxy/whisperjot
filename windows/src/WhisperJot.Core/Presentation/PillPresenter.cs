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
using WhisperJot.Core.Session;

namespace WhisperJot.Core.Presentation;

/// <summary>What the pill looks like.</summary>
public enum PillKind
{
    /// <summary>Not shown.</summary>
    Hidden,
    /// <summary>Recording while the key is held, with the level meter.</summary>
    Listening,
    /// <summary>Recording hands-free, with the meter and a stop hint.</summary>
    ListeningLocked,
    /// <summary>Waiting for the transcript.</summary>
    Processing,
    /// <summary>The text landed.</summary>
    Success,
    /// <summary>A neutral message (copied, offline, a coaching hint).</summary>
    Notice,
    /// <summary>An error; the recording is in History where one exists.</summary>
    Error,
}

/// <summary>One pill frame.</summary>
/// <param name="Kind">The look.</param>
/// <param name="Text">The line shown, if any.</param>
/// <param name="DismissAfter">Hide after this long; null stays until the next state.</param>
public sealed record PillContent(PillKind Kind, string? Text = null, TimeSpan? DismissAfter = null)
{
    /// <summary>Not shown.</summary>
    public static PillContent Hidden { get; } = new(PillKind.Hidden);
}

/// <summary>
/// Turns the coordinator's state into what the pill says, with the macOS app's
/// copy and timings. Owner-thread only: it remembers consecutive no-speech
/// sessions, because two in a row means the microphone is the problem.
/// </summary>
public sealed class PillPresenter
{
    private static readonly TimeSpan SuccessDismiss = TimeSpan.FromSeconds(0.7);
    private static readonly TimeSpan ShortNotice = TimeSpan.FromSeconds(2);
    private static readonly TimeSpan HintNotice = TimeSpan.FromSeconds(3);
    private static readonly TimeSpan Notice = TimeSpan.FromSeconds(4);
    private static readonly TimeSpan LongNotice = TimeSpan.FromSeconds(5);

    /// <summary>How long a held dictation runs before the pill shows its timer, as on macOS; hands-free shows it at once.</summary>
    public static readonly TimeSpan TimerAppearsAfter = TimeSpan.FromSeconds(10);

    private readonly Func<string> _serviceName;
    private readonly Func<bool> _hasServiceKey;
    private readonly Func<string> _hotkeyName;
    private readonly Func<bool> _serviceRunsHere;
    private int _consecutiveSilent;

    /// <summary>Creates the presenter.</summary>
    /// <param name="serviceName">The transcription service's display name, read per message.</param>
    /// <param name="hasServiceKey">Whether that service has a key saved.</param>
    /// <param name="hotkeyName">The dictation key's display name.</param>
    /// <param name="serviceRunsHere">Whether that service is a model on this PC, whose only missing piece can be its download.</param>
    public PillPresenter(Func<string> serviceName, Func<bool> hasServiceKey, Func<string> hotkeyName, Func<bool>? serviceRunsHere = null)
    {
        _serviceName = serviceName;
        _hasServiceKey = hasServiceKey;
        _hotkeyName = hotkeyName;
        _serviceRunsHere = serviceRunsHere ?? (() => false);
    }

    /// <summary>The timer's text: "0:07", "12:30".</summary>
    /// <param name="elapsed">How long the dictation has run.</param>
    public static string Timer(TimeSpan elapsed)
    {
        var seconds = (int)Math.Max(0, elapsed.TotalSeconds);
        return string.Create(CultureInfo.InvariantCulture, $"{seconds / 60}:{seconds % 60:00}");
    }

    /// <summary>
    /// How long until <see cref="Timer"/> next changes its text: the pill
    /// redraws its clock then, whether or not the meter or an animation runs.
    /// Always positive, so a tick that comes a little early asks again at once.
    /// </summary>
    /// <param name="elapsed">How long the dictation has run.</param>
    public static TimeSpan UntilTimerChanges(TimeSpan elapsed)
    {
        var fraction = Math.Max(0, elapsed.Ticks) % TimeSpan.TicksPerSecond;
        return TimeSpan.FromTicks(TimeSpan.TicksPerSecond - fraction);
    }

    /// <summary>
    /// The line under the processing meter, with the macOS app's copy: it
    /// changes once the wait passes <see cref="WhisperJot.Core.Transcription.TimeoutPolicy.SlowStateUI"/>.
    /// </summary>
    /// <param name="slow">The slow deadline has passed in this wait.</param>
    public static string Processing(bool slow) => slow ? "Still working…" : "Transcribing…";

    /// <summary>The pill for <paramref name="state"/>.</summary>
    /// <param name="state">The coordinator's state.</param>
    /// <param name="coachingHint">The coordinator's hint, if any.</param>
    /// <param name="silence">Why the last session had no speech.</param>
    public PillContent Present(DictationState state, string? coachingHint, SilenceReason silence)
    {
        if (state is not DictationState.Done { Outcome: DictationOutcome.Silent } && state.IsTerminal)
        {
            _consecutiveSilent = 0;
        }
        return state switch
        {
            DictationState.Warming or DictationState.Recording { Locked: false } =>
                new(PillKind.Listening, coachingHint),
            DictationState.Recording { Locked: true } =>
                new(PillKind.ListeningLocked, coachingHint ?? $"Hands-free — press {_hotkeyName()} to stop"),
            DictationState.Finalizing or DictationState.Transcribing or DictationState.Inserting =>
                new(PillKind.Processing),
            DictationState.Done done => Outcome(done.Outcome, silence),
            DictationState.Failed failed => new(PillKind.Error, coachingHint ?? Copy(failed.Failure), LongNotice),
            // A short tap or a refused start explains itself; a deliberate cancel needs no words.
            DictationState.Cancelled or DictationState.Idle => coachingHint is null
                ? PillContent.Hidden
                : new(PillKind.Notice, coachingHint, HintNotice),
            _ => PillContent.Hidden,
        };
    }

    private PillContent Outcome(DictationOutcome outcome, SilenceReason silence)
    {
        switch (outcome)
        {
            case DictationOutcome.Inserted:
                return new(PillKind.Success, DismissAfter: SuccessDismiss);
            case DictationOutcome.CopiedToClipboard:
                return new(PillKind.Notice, "Copied — press Ctrl+V to paste", Notice);
            case DictationOutcome.AwaitingChip:
                return new(PillKind.Notice, "Delivery interrupted — copy the full text from History", LongNotice);
            case DictationOutcome.HeldForSecureField:
                return new(PillKind.Notice, "A password field had focus — saved to History", Notice);
            case DictationOutcome.QueuedForRetry:
                return new(PillKind.Notice, "You're offline — saved to History", Notice);
            case DictationOutcome.Silent:
                _consecutiveSilent++;
                if (silence == SilenceReason.TooNoisy)
                {
                    // The one no-speech case with a kept recording, so say where it went.
                    return new(PillKind.Notice, "Too noisy to make out speech — saved to History", Notice);
                }
                return _consecutiveSilent >= 2
                    ? new(PillKind.Notice, "Didn't catch any speech — check your microphone's input level in Windows Sound settings", LongNotice)
                    : new(PillKind.Notice, "Didn't catch any speech", ShortNotice);
            default:
                return PillContent.Hidden;
        }
    }

    private string Copy(DictationFailure failure) => failure switch
    {
        DictationFailure.Network => $"Couldn't reach {_serviceName()} — saved to History",
        DictationFailure.Auth => _hasServiceKey()
            ? "API key isn't working — saved to History"
            : $"Add your {_serviceName()} API key in Settings — recording saved to History",
        DictationFailure.ModelAccess when _serviceRunsHere() => $"Download {_serviceName()} in Settings › Transcription — recording saved to History",
        DictationFailure.ModelAccess => $"{_serviceName()} refused the model — check Settings › Advanced. Saved to History",
        DictationFailure.BadRequest => "Couldn't process this recording — retry from History",
        DictationFailure.RateLimited => "Rate limited — recording saved to History",
        DictationFailure.NoMicrophone => "No microphone found — connect one to dictate",
        DictationFailure.QuotaExhausted => "Check your service account and quota — saved to History",
        DictationFailure.Timeout => "Timed out — saved to History",
        DictationFailure.LocalModel => $"{_serviceName()} couldn't transcribe that — saved to History",
        DictationFailure.Validation => "Couldn't transcribe — saved to History",
        DictationFailure.SafetyBlocked => "The API declined this one — saved to History",
        DictationFailure.NoAudio => "Mic didn't start in time — try again",
        DictationFailure.Audio => "Mic didn't start — try again",
        DictationFailure.Storage => "Disk problem — couldn't save the audio",
        _ => "Something went wrong — saved to History",
    };
}
