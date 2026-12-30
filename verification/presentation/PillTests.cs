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

using WhisperJot.Core.History;
using WhisperJot.Core.Presentation;
using WhisperJot.Core.Session;
using WhisperJot.Core.Transcription;

public sealed class PillTests
{
    private sealed class QueueSpy
    {
        private readonly Queue<Action> _callbacks = [];
        internal void TryEnqueue(Action callback) => _callbacks.Enqueue(callback);
        internal void Flush()
        {
            while (_callbacks.TryDequeue(out var callback)) { callback(); }
        }
    }

    private sealed class TimerSpy { public void Stop() {} }
    private QueueSpy DispatcherQueue { get; } = new();
    private readonly TimerSpy _dismissTimer = new();
    private readonly HeldBackgroundNotice _notices = new();
    private readonly PillPresenter _presenter = new(() => "local", () => true, () => "Ctrl");
    private readonly List<PillContent> _displayed = [];
    private bool _resting = true, _hiding, _visible = true;
    private DictationState? _shownState;
    private string? _shownHint;
    private PillTests _coordinator => this;
    private DictationState State { get; set; } = new DictationState.Idle();
    private string? CoachingHint { get; set; }
    private SilenceReason LastSilenceReason => SilenceReason.NoSpeech;

    private void Render(PillContent content)
    {
        if (content.Kind == PillKind.Hidden) { Rest(); return; }
        _resting = _hiding = false;
        _visible = true;
        _displayed.Add(content);
    }

    private void Idle() => _resting = true;

    private void Transition(DictationState next)
    {
        State = next;
        OnCoordinatorChanged(this, EventArgs.Empty);
    }

    /* handlers */

    [Fact]
    public void The_words_missing_notice_survives_a_simultaneous_drain()
    {
        var failures = new List<string>();
        var outcomes = new[] { DictationOutcome.Inserted, DictationOutcome.CopiedToClipboard, DictationOutcome.HeldForSecureField };
        foreach (var why in Enum.GetValues<MissingWords>())
        foreach (var result in outcomes)
        foreach (bool drain in new[] { false, true })
        {
            var p = new PillTests();
            p.Transition(new DictationState.Inserting());
            p.Transition(new DictationState.Done(result));
            var first = p._displayed.ToArray();
            p.OnWordsMissing(null, new WordsMissingEventArgs(why));
            if (drain)
            {
                p.OnTranscriptionSucceeded(null, EventArgs.Empty);
                p.OnDrained(null, new RetryDrainedEventArgs(1));
            }
            p.DispatcherQueue.Flush();
            Assert.Equal(first, p._displayed);
            var warning = BackgroundNotices.WordsMissing(why);
            p.Rest();
            Assert.Equal(warning, p._displayed[^1]);
            p.Rest();
            if (drain) { Assert.Equal(BackgroundNotices.Drained(1), p._displayed[^1]); }
            p.Rest();
            if (p._displayed.Count(item => item == warning) != 1)
            {
                failures.Add($"{why} {result} drain={drain} last={p._displayed[^1].Text}");
            }
        }
        Assert.True(failures.Count == 0, string.Join(Environment.NewLine, failures));
    }

    [Fact]
    public void Background_notices_never_overwrite_an_active_meter_or_terminal_result()
    {
        foreach (bool resting in new[] { false, true })
        foreach (bool hiding in new[] { false, true })
        foreach (bool visible in new[] { false, true })
        foreach (bool active in new[] { false, true })
        foreach (bool recovered in new[] { false, true })
        foreach (bool success in new[] { false, true })
        {
            var p = new PillTests { _resting = resting, _hiding = hiding, _visible = visible };
            if (active) { p.State = new DictationState.Recording(false); }
            bool free = !active && (resting || hiding || !visible);
            if (recovered) { p.OnRecovered(null, new RecoveredDictationEventArgs(false)); }
            else { p.OnDrainBlocked(null, new RetryBlockedEventArgs(new TranscriptionException(TranscriptionErrorKind.Auth))); }
            if (success) { p.OnTranscriptionSucceeded(null, EventArgs.Empty); }
            p.DispatcherQueue.Flush();
            Assert.Equal(free ? 1 : 0, p._displayed.Count);
            p.State = new DictationState.Idle();
            p.Rest();
            p.Rest();
            Assert.Equal(!free && success && !recovered ? 0 : 1, p._displayed.Count);
        }
    }

    [Fact]
    public void Meter_updates_do_not_advance_the_consecutive_silence_counter()
    {
        for (int count = 0; count <= 20; count++)
        {
            var p = new PillTests();
            for (int i = 0; i < 2; i++)
            {
                p.Transition(new DictationState.Recording(false));
                p.Transition(new DictationState.Finalizing());
                p.Transition(new DictationState.Done(DictationOutcome.Silent));
                for (int update = 0; update < count; update++) { p.OnCoordinatorChanged(null, EventArgs.Empty); }
                Assert.Equal(3 * (i + 1), p._displayed.Count);
                Assert.Equal(i == 1, p._displayed[^1].Text!.Contains("input level", StringComparison.Ordinal));
            }
        }
    }
}
