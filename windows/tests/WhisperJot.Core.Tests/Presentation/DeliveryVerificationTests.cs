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

using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.History;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Insertion;
using WhisperJot.Core.Presentation;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Tests.History;
using WhisperJot.Core.Tests.Insertion;
using WhisperJot.Core.Tests.Session;
using static WhisperJot.Core.Session.DictationState;

namespace WhisperJot.Core.Tests.Presentation;

public sealed class DeliveryVerificationTests
{
    private enum Route { Type, Secure, Unknown, NoWindow, BlockedInput, Shell, Exception, PartialType, Exhausted, Workstation }

    private sealed class DelayedFocus(int pauseAt) : IFocusInspector
    {
        private int _calls;
        public TaskCompletionSource<FocusVerdict> Answer { get; } = new();
        public CancellationToken Pending { get; private set; }

        public Task<FocusVerdict> InspectAsync(DictationContext context, CancellationToken cancellationToken)
        {
            if (++_calls != pauseAt)
            {
                return Task.FromResult(FocusVerdict.InTarget);
            }
            Pending = cancellationToken;
            // Simulate an inspection already returning the same window when cancellation arrives.
            return Answer.Task;
        }
    }

    [Theory]
    [InlineData(false, false, false)]
    [InlineData(false, true, false)]
    [InlineData(false, false, true)]
    [InlineData(true, false, false)]
    [InlineData(true, true, false)]
    [InlineData(true, false, true)]
    public void Lock_or_quit_during_focus_check_stops_the_next_press_and_keeps_the_words(
        bool quit, bool paste, bool partial)
    {
        using var temp = new TempLayout();
        var clock = new FakeTimeProvider();
        var board = new FakeClipboard("before");
        var keyboard = new FakeKeyboard();
        if (partial) { keyboard.StopsAfter.Enqueue(2); }
        var focus = new DelayedFocus(paste || partial ? 2 : 1);
        using var paster = new ClipboardPaster(board, keyboard, clock);
        var ladder = new InsertionCoordinator(paster, keyboard, focus, new FakeForeground(), new FakeKeyboardState(), time: clock);
        var owner = new TestDispatcher();
        string text = paste ? "clean\ntext" : "clean";
        var speech = new FakeTranscription(clock) { Result = new("raw", text, "test") };
        using var c = new DictationCoordinator(owner, new DictationCoordinatorDependencies(
            () => new FakeCapture(clock), speech, ladder, temp.Layout) { Time = clock });
        owner.Run(() => c.Handle(HotkeyIntent.Begin));
        owner.Pump();
        var folder = c.ActiveSessionFolder!;
        owner.Run(() => c.Handle(HotkeyIntent.Finalize));
        owner.Pump();
        Assert.IsType<Inserting>(c.State);
        Assert.Equal(text, SessionMetaFile.TryRead(folder)?.CleanedTranscript);
        Assert.Equal(paste ? text : "before", board.CurrentText);

        owner.Run(quit ? c.BeginTermination : c.WorkstationLocked);
        Assert.True(focus.Pending.IsCancellationRequested);
        Task? shutdown = null;
        if (quit)
        {
            owner.Run(() => shutdown = c.PrepareForTerminationAsync());
            Assert.False(shutdown!.IsCompleted);
        }
        focus.Answer.SetResult(FocusVerdict.InTarget);
        owner.Pump();
        clock.Advance(ClipboardPaster.RestoreDelay);
        owner.Pump();
        Assert.True(shutdown?.IsCompletedSuccessfully ?? true);
        Assert.Equal(partial ? "cl" : null, keyboard.Typed);
        Assert.Equal(0, keyboard.Pastes);
        Assert.Equal("before", board.CurrentText);
        Assert.Equal(new Done(DictationOutcome.AwaitingChip), c.State);
        Assert.Equal(SessionStatus.AwaitingChip, SessionMetaFile.TryRead(folder)?.Status);
        Assert.Equal(text, c.LastResult);
        var message = new PillPresenter(() => "local", () => true, () => "Ctrl")
            .Present(c.State, null, SilenceReason.NoSpeech);
        Assert.Contains("History", message.Text, StringComparison.Ordinal);
        Assert.Null(EarconCues.For(new Inserting(), c.State, TimeSpan.FromSeconds(1)));
    }

    [Fact]
    public void Copied_requires_a_complete_clipboard_write()
    {
        var violations = new List<string>();
        var cases = from route in Enum.GetValues<Route>() from refuse in new[] { false, true } select (route, refuse);
        foreach (var (route, refuse) in cases)
        {
            Replay(violations, route, refuse);
        }
        Assert.True(violations.Count == 0, string.Join(Environment.NewLine, violations));
    }

    private static void Replay(List<string> violations, Route route, bool refuse)
    {
        using var temp = new TempLayout();
        var clock = new FakeTimeProvider();
        var board = new FakeClipboard("before") { WritesRefused = refuse };
        var keyboard = new FakeKeyboard { TypingWorks = route != Route.Exhausted, PasteWorks = false };
        if (route == Route.PartialType)
        {
            keyboard.StopsAfter.Enqueue(2);
            keyboard.StopsAfter.Enqueue(0);
        }
        var focus = new FakeFocus(route switch
        {
            Route.Secure => FocusVerdict.SecureField,
            Route.Unknown => FocusVerdict.Unknown,
            _ => FocusVerdict.InTarget,
        });
        if (route == Route.Exception) { focus.Failure = new InvalidOperationException("scripted refusal"); }
        var front = new FakeForeground
        {
            ProcessId = route == Route.NoWindow ? null : 41,
            AcceptsSyntheticInput = route != Route.BlockedInput,
            IsShellSurface = route == Route.Shell,
        };
        using var paste = new ClipboardPaster(board, keyboard, clock);
        var ladder = new InsertionCoordinator(paste, keyboard, focus, front, new FakeKeyboardState(), time: clock);
        var dispatcher = new TestDispatcher();
        var mic = new FakeCapture(clock);
        var speech = new FakeTranscription(clock);
        var history = new HistoryStore(temp.Layout, time: clock);
        using var c = new DictationCoordinator(dispatcher, new DictationCoordinatorDependencies(
            () => mic, speech, ladder, temp.Layout) { Time = clock });
        c.SessionUpdated += (_, e) => history.IndexIfPresent(e.Meta, e.Folder);
        dispatcher.Run(() => Assert.True(c.Handle(HotkeyIntent.Begin)));
        dispatcher.Pump();
        var folder = c.ActiveSessionFolder!;
        File.WriteAllBytes(FileLayout.AudioPcm(folder), new byte[32_000]);
        if (route == Route.Workstation) { dispatcher.Run(c.WorkstationLocked); }
        else { dispatcher.Run(() => c.Handle(HotkeyIntent.Finalize)); }
        dispatcher.Pump();
        Assert.True(c.State.IsTerminal);
        Assert.Equal(1, speech.Calls);
        history.Reindex();
        var row = Assert.Single(history.Records());
        Assert.Equal("clean", row.DisplayText);
        Assert.Equal("clean", c.LastResult);
        var message = new PillPresenter(() => "local", () => true, () => "Ctrl")
            .Present(c.State, null, SilenceReason.NoSpeech);
        var sound = EarconCues.For(new Inserting(), c.State, TimeSpan.FromSeconds(1));
        if (route == Route.Type)
        {
            Assert.Equal("clean", keyboard.Typed);
            Assert.Equal("before", board.CurrentText);
            Assert.Equal(PillKind.Success, message.Kind);
            Assert.Equal(SessionStatus.Inserted, row.Status);
        }
        else if (route == Route.Secure)
        {
            Assert.Null(keyboard.Typed);
            Assert.Equal(0, keyboard.Pastes);
            Assert.Equal("before", board.CurrentText);
            Assert.Null(sound);
            Assert.Equal(SessionStatus.HeldSecure, row.Status);
        }
        else
        {
            Assert.Equal(route == Route.PartialType ? "cl" : null, keyboard.Typed);
            bool promised = c.State is Done { Outcome: DictationOutcome.CopiedToClipboard }
                || message.Text?.Contains("Copied", StringComparison.Ordinal) == true
                || row.Status == SessionStatus.CopiedToClipboard || sound == Earcon.Success;
            if (promised != (board.CurrentText == "clean"))
            {
                violations.Add($"{route}: board={board.CurrentText}, status={row.Status}, cue={sound}, pill={message.Text}");
            }
            if (!refuse)
            {
                Assert.Equal("clean", board.CurrentText);
                Assert.Equal(SessionStatus.CopiedToClipboard, row.Status);
                Assert.Equal(Earcon.Success, sound);
                Assert.Contains("Copied", message.Text, StringComparison.Ordinal);
            }
        }
    }

    private static DictationState[] States() =>
    [
        new Idle(), new Warming(), new Recording(false), new Recording(true), new Finalizing(),
        new Transcribing(), new Inserting(), new Cancelled(),
        .. Enum.GetValues<DictationOutcome>().Select(o => new Done(o)),
        .. Enum.GetValues<DictationFailure>().Select(f => new Failed(f)),
    ];

    [Fact]
    public void Every_pill_and_tray_prioritizes_active_work()
    {
        var states = States();
        Assert.Equal(28, states.Length);
        var cases = from service in Enum.GetValues<TranscriptionProvider>()
                    from ready in new[] { false, true }
                    from state in states
                    from silence in Enum.GetValues<SilenceReason>()
                    from hint in new string?[] { null, "hint" }
                    select (service, ready, state, silence, hint);
        foreach (var (service, ready, state, silence, hint) in cases)
        {
            var pill = new PillPresenter(() => service.DisplayName(), () => ready, () => "Ctrl", () => service.RunsOnThisPc());
            var result = pill.Present(state, hint, silence);
            var tooltip = TrayStatus.For("app", state, service, ready);
            var kind = state switch
            {
                Warming or Recording { Locked: false } => PillKind.Listening,
                Recording => PillKind.ListeningLocked,
                Finalizing or Transcribing or Inserting => PillKind.Processing,
                Failed => PillKind.Error,
                Done { Outcome: DictationOutcome.Inserted } => PillKind.Success,
                Idle or Cancelled when hint is null => PillKind.Hidden,
                _ => PillKind.Notice,
            };
            Assert.Equal(kind, result.Kind);
            Assert.Equal(state.IsAtRest && ready, tooltip == "app");
            if (!state.IsAtRest)
            {
                Assert.Equal(TrayStatus.For("app", state, service, !ready), tooltip);
                Assert.Null(result.DismissAfter);
            }
            if (kind is PillKind.Error or PillKind.Notice)
            {
                Assert.False(string.IsNullOrWhiteSpace(result.Text));
                Assert.True(result.DismissAfter > TimeSpan.Zero);
            }
            Assert.Equal(state is Recording { Locked: true }, tooltip.Contains("hands-free", StringComparison.Ordinal));
        }
    }

    [Fact]
    public void Every_state_pair_and_cancel_threshold_selects_the_right_cue()
    {
        var states = States();
        var cases = from before in states from after in states
                    from ticks in new[] { 4_999_999, 5_000_000, 5_000_001 } select (before, after, ticks);
        foreach (var (before, after, ticks) in cases)
        {
            Earcon? expected = after switch
            {
                Warming => Earcon.Start,
                Recording { Locked: true } when before is Warming or Recording { Locked: false } => Earcon.Lock,
                Failed => Earcon.Error,
                Cancelled when ticks > 5_000_000 => Earcon.Cancel,
                Done { Outcome: DictationOutcome.Inserted or DictationOutcome.CopiedToClipboard } => Earcon.Success,
                Transcribing or Done { Outcome: DictationOutcome.Silent } when before is Finalizing => Earcon.Stop,
                _ => null,
            };
            Assert.Equal(expected, EarconCues.For(before, after, TimeSpan.FromTicks(ticks)));
        }
    }
}
