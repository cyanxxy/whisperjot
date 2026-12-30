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

using WhisperJot.Core.Audio;
using WhisperJot.Core.History;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Session;
using WhisperJot.Core.Transcription;
using static WhisperJot.Core.Session.DictationState;

namespace WhisperJot.Core.Tests.Session;

/// <summary>A port of the macOS DictationCoordinatorTests: the same scenarios, the same promises.</summary>
public sealed class DictationCoordinatorTests
{
    private static AudioCaptureResult Seconds(double seconds, float peak = 1.0f, bool trustworthy = true) =>
        new((long)(seconds * 16_000), TimeSpan.FromSeconds(seconds), [], peak, trustworthy);

    // Happy paths

    [Fact]
    public void A_partial_transcript_is_delivered_and_marked()
    {
        using var h = new CoordinatorHarness();
        h.Transcription.Result = new TranscriptionResult("raw", "clean", "test", IsPartial: true);
        var told = new List<MissingWords>();
        h.Coordinator.WordsMissing += (_, e) => told.Add(e.Why);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();

        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
        Assert.Equal("clean", h.Inserter.InsertedText);
        Assert.Equal(SessionStatus.Inserted, h.Updates[^1].Status);
        Assert.True(h.Updates[^1].IsPartial);
        Assert.Equal([MissingWords.ModelStoppedEarly], told);
    }

    [Theory]
    [InlineData(0.0, false)] // the microphone coming up
    [InlineData(1.4, true)]
    public void A_hole_in_the_recording_is_said_once_the_text_is_in(double gapAt, bool said)
    {
        using var h = new CoordinatorHarness();
        h.Capture.Result = new AudioCaptureResult(32_000, TimeSpan.FromSeconds(2), [gapAt]);
        var told = new List<MissingWords>();
        h.Coordinator.WordsMissing += (_, e) => told.Add(e.Why);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();

        Assert.Equal("clean", h.Inserter.InsertedText);
        Assert.Equal(said ? [MissingWords.MicrophoneDroppedOut] : [], told);
    }

    [Fact]
    public void A_microphone_slow_to_open_is_not_called_listening()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        Assert.Null(h.Coordinator.CoachingHint);

        h.Elapse(DictationCoordinator.SoundExpectedWithin + TimeSpan.FromMilliseconds(40));
        Assert.Equal(DictationCoordinator.StartingMicrophoneHint, h.Coordinator.CoachingHint);

        h.Level(0.2f);
        h.Pump();
        Assert.Null(h.Coordinator.CoachingHint);
    }

    [Fact]
    public void Hold_and_release_inserts_the_cleaned_text()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        Assert.Equal(new Recording(false), h.State);
        Assert.True(h.Capture.Started);

        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
        Assert.Equal("clean", h.Inserter.InsertedText);
        Assert.Equal("clean", h.Coordinator.LastResult);
        Assert.Equal(SessionStatus.Inserted, h.Updates[^1].Status);
        Assert.Equal("test", h.Updates[^1].ModelId);
    }

    [Fact]
    public void An_observer_that_throws_while_inserting_does_not_wedge_the_coordinator()
    {
        // The app's tray and pill read Credential Manager and lay out windows in
        // these handlers. One throw there used to strand the session in
        // Inserting, which has no exit, so every later press was refused.
        using var h = new CoordinatorHarness();
        h.Coordinator.Changed += (_, _) =>
        {
            if (h.Coordinator.State is Inserting)
            {
                throw new InvalidOperationException("observer bug");
            }
        };
        h.Coordinator.SessionUpdated += (_, _) => throw new InvalidOperationException("History bug");

        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
        Assert.Equal("clean", h.Inserter.InsertedText);
        // Subscribers after the one that threw still hear every update.
        Assert.Equal(SessionStatus.Inserted, h.Updates[^1].Status);

        Assert.True(h.Handle(HotkeyIntent.Begin));
    }

    [Fact]
    public void An_observer_that_throws_on_key_down_does_not_strand_the_recording()
    {
        using var h = new CoordinatorHarness();
        h.Coordinator.Changed += (_, _) =>
        {
            if (h.Coordinator.State is Warming)
            {
                throw new InvalidOperationException("observer bug");
            }
        };

        Assert.True(h.Handle(HotkeyIntent.Begin));
        h.Pump();
        Assert.Equal(new Recording(false), h.State);
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
    }

    [Fact]
    public void Clearing_the_last_result_forgets_it_without_disturbing_the_session()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal("clean", h.Coordinator.LastResult);

        // "Delete all History" leaves no dictation it deleted one paste away.
        h.Dispatcher.Run(h.Coordinator.ClearLastResult);
        Assert.Null(h.Coordinator.LastResult);
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
    }

    [Fact]
    public void A_failing_history_write_while_completing_still_inserts_the_words()
    {
        // meta.json on disk is the record and the next reindex rebuilds the
        // index from it, so a History hiccup is no reason to withhold the text.
        using var h = new CoordinatorHarness();
        h.Coordinator.SessionUpdated += (_, e) =>
        {
            if (e.Meta.Status == SessionStatus.Transcribing && e.Meta.RawTranscript is not null)
            {
                throw new InvalidOperationException("History is unavailable");
            }
        };
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();

        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
        Assert.Equal("clean", h.Inserter.InsertedText);
        Assert.Equal(SessionStatus.Inserted, h.Updates[^1].Status);
    }

    [Fact]
    public void Still_speaking_at_key_up_carries_the_capture()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Level(0.6f); // mid-word at the moment of release
        h.Pump();
        h.Handle(HotkeyIntent.Finalize);
        h.Pump();
        Assert.Equal(0, h.Capture.StopCount); // still talking: the mic stays open

        h.Level(0.0f); // they finish
        h.Settle();
        Assert.Equal(1, h.Capture.StopCount);
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
    }

    [Fact]
    public void A_quiet_release_stops_immediately()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Level(0.01f);
        h.Pump();
        h.Handle(HotkeyIntent.Finalize);
        h.Pump();
        Assert.Equal(1, h.Capture.StopCount);
    }

    [Fact]
    public void Screen_terms_ride_with_the_transcription()
    {
        using var h = new CoordinatorHarness(screenTerms: (_, _) => Task.FromResult<IReadOnlyList<string>>(["WhisperJot"]));
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
        Assert.Equal(["WhisperJot"], h.Transcription.SeenContext?.Terms);
    }

    [Fact]
    public void Slow_screen_terms_never_delay_the_words()
    {
        var never = new TaskCompletionSource<IReadOnlyList<string>>();
        using var h = new CoordinatorHarness(screenTerms: (_, _) => never.Task);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
        Assert.Empty(h.Transcription.SeenContext!.Terms);
    }

    [Fact]
    public void A_slow_microphone_never_blocks_the_owner()
    {
        using var h = new CoordinatorHarness();
        h.Capture.StartDelay = TimeSpan.FromMilliseconds(400);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        Assert.Equal(new Warming(), h.State);

        h.WaitUntil(() => h.State is Recording);
        Assert.True(h.Capture.Started);
    }

    [Fact]
    public void Key_up_alone_allows_a_pending_open_to_finish()
    {
        using var h = new CoordinatorHarness();
        h.Capture.StartDelay = TimeSpan.FromSeconds(1);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Handle(HotkeyIntent.Finalize);
        Assert.IsType<Finalizing>(h.State);
        Assert.Equal(0, h.Capture.StopCount);
        h.Settle();
        Assert.True(h.Capture.Started);
        Assert.Equal(1, h.Capture.StopCount);
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    [InlineData(true, true)]
    public void Lock_or_quit_revokes_a_pending_open_even_after_key_up(bool quit, bool released)
    {
        using var h = new CoordinatorHarness();
        h.Capture.StartDelay = TimeSpan.FromSeconds(3);
        h.Capture.Result = Seconds(0);
        h.Handle(HotkeyIntent.Begin);
        h.Elapse(TimeSpan.FromSeconds(1));
        Assert.IsType<Warming>(h.State);
        if (released)
        {
            h.Handle(HotkeyIntent.Finalize);
            Assert.IsType<Finalizing>(h.State);
        }
        h.Dispatcher.Run(quit ? h.Coordinator.BeginTermination : h.Coordinator.WorkstationLocked);
        h.Elapse(TimeSpan.FromSeconds(4));
        if (quit)
        {
            h.RunToCompletion(h.Coordinator.PrepareForTerminationAsync);
        }
        Assert.False(h.Capture.Started);
        Assert.Equal(1, h.Capture.StopCount);
        Assert.Equal(0, h.Transcription.Calls);
        Assert.Single(h.Discarded);
        Assert.Equal(new Failed(DictationFailure.NoAudio), h.State);
    }

    [Fact]
    public void Quit_before_the_deferred_start_prevents_opening_the_microphone()
    {
        using var h = new CoordinatorHarness();
        h.Capture.Result = Seconds(0);
        h.Handle(HotkeyIntent.Begin);
        h.Dispatcher.Run(h.Coordinator.BeginTermination);
        h.Pump();
        h.RunToCompletion(h.Coordinator.PrepareForTerminationAsync);
        Assert.False(h.Capture.Started);
        Assert.Equal(1, h.Capture.StopCount);
    }

    [Fact]
    public void Esc_while_the_microphone_opens_cancels_and_stops_it()
    {
        using var h = new CoordinatorHarness();
        h.Capture.StartDelay = TimeSpan.FromMilliseconds(400);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Handle(HotkeyIntent.Cancel);
        h.Elapse(TimeSpan.FromSeconds(1));

        Assert.Equal(new Cancelled(), h.State);
        Assert.Equal(1, h.Capture.StopCount);
    }

    [Fact]
    public void A_lock_during_warming_is_applied_when_the_engine_starts()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Handle(HotkeyIntent.LockIn);
        Assert.True(h.Coordinator.IsHandsFreePending);
        h.Pump();
        Assert.Equal(new Recording(true), h.State);
    }

    // Zero frames, blips and silence

    [Fact]
    public void Zero_frames_on_a_real_hold_is_a_no_audio_failure()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Capture.Result = Seconds(0);
        h.Time.Advance(TimeSpan.FromSeconds(2)); // a deliberate hold with zero buffers (F21)
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(new Failed(DictationFailure.NoAudio), h.State);
        Assert.Null(h.Inserter.InsertedText);
    }

    [Fact]
    public void Zero_frames_on_a_quick_blip_is_silent()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Capture.Result = Seconds(0);
        h.Handle(HotkeyIntent.Finalize); // the first buffer never landed
        h.Settle();
        Assert.Equal(new Done(DictationOutcome.Silent), h.State);
    }

    [Fact]
    public void A_micro_clip_is_discarded_and_never_uploaded()
    {
        using var h = new CoordinatorHarness();
        h.Transcription.Error = new TranscriptionException(TranscriptionErrorKind.Network, "should never be called");
        h.Handle(HotkeyIntent.Begin);
        h.Capture.Result = new AudioCaptureResult(3_000, TimeSpan.FromSeconds(0.19), []);
        h.Time.Advance(TimeSpan.FromSeconds(2));
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(new Done(DictationOutcome.Silent), h.State);
        Assert.Single(h.Discarded);
        Assert.Equal(0, h.Transcription.Calls);
    }

    [Fact]
    public void A_long_hold_the_microphone_dropped_out_of_is_the_microphones_failure()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Capture.Result = new AudioCaptureResult(1_600, TimeSpan.FromSeconds(0.1), [0.1]);
        h.Time.Advance(TimeSpan.FromSeconds(2));
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(new Failed(DictationFailure.NoAudio), h.State);
        Assert.Equal(0, h.Transcription.Calls);
    }

    [Fact]
    public void A_discard_the_disk_refuses_leaves_a_marked_folder_that_reindex_finishes()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        var folder = h.Coordinator.ActiveSessionFolder!;
        h.Capture.Result = Seconds(1);

        using (WhisperJot.Core.Tests.History.Unmovable.Hold(folder))
        {
            h.Handle(HotkeyIntent.Cancel);
            h.Pump();
        }

        Assert.Single(h.Discarded);
        var left = SessionMetaFile.TryRead(folder);
        Assert.NotNull(left);
        Assert.Equal(SessionStatus.Cancelled, left.Status);
        Assert.Equal(SessionMetaFile.DiscardedCode, left.ErrorCode);

        var store = new HistoryStore(new WhisperJot.Core.Storage.FileLayout(h.Sandbox));
        store.Reindex();

        Assert.False(Directory.Exists(folder));
        Assert.Empty(store.AllIdsForTesting());
        // Pooled connections keep history.sqlite open, and Windows will not
        // delete an open file when the harness removes the sandbox.
        Microsoft.Data.Sqlite.SqliteConnection.ClearAllPools();
    }

    [Fact]
    public void A_short_cancel_discards_but_a_long_cancel_keeps()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Capture.Result = Seconds(1);
        h.Handle(HotkeyIntent.Cancel);
        h.Pump();
        Assert.Single(h.Discarded);

        h.Discarded.Clear();
        h.Handle(HotkeyIntent.Begin);
        h.Capture.Result = Seconds(60);
        h.Handle(HotkeyIntent.Cancel);
        h.Pump();
        Assert.Empty(h.Discarded); // a 60 s cancelled recording stays recoverable
        Assert.Equal(SessionStatus.Cancelled, h.Updates[^1].Status);
    }

    // Engine and disk failures

    [Fact]
    public void An_engine_start_failure_names_the_missing_mic_and_stores_nothing()
    {
        using var h = new CoordinatorHarness();
        h.Capture.StartError = new AudioCaptureException(AudioCaptureError.NoMicrophone, "no input device");
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        Assert.Equal(new Failed(DictationFailure.NoMicrophone), h.State);
        Assert.Single(h.Discarded);
    }

    [Fact]
    public void Locking_the_pc_ends_a_hands_free_recording_and_keeps_its_words()
    {
        using var h = new CoordinatorHarness();
        h.Capture.Result = Seconds(20);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Handle(HotkeyIntent.LockIn);
        Assert.Equal(new Recording(true), h.State);

        h.Dispatcher.Run(h.Coordinator.WorkstationLocked);
        h.Settle();

        Assert.Equal(1, h.Transcription.Calls);
        // Never typed into whatever is in front after an unlock.
        Assert.True(h.Inserter.LastContext?.CopyOnly);
    }

    [Fact]
    public void Locking_the_pc_leaves_a_session_already_in_flight_alone()
    {
        using var h = new CoordinatorHarness();
        h.Transcription.Delay = TimeSpan.FromSeconds(5);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Handle(HotkeyIntent.Finalize);
        h.WaitUntil(() => h.State is Transcribing);

        h.Dispatcher.Run(h.Coordinator.WorkstationLocked);

        Assert.Equal(new Transcribing(), h.State);
    }

    [Fact]
    public void A_microphone_that_fails_after_an_early_release_is_named_not_called_silence()
    {
        using var h = new CoordinatorHarness();
        h.Capture.StartDelay = TimeSpan.FromMilliseconds(400);
        h.Capture.StartError = new AudioCaptureException(AudioCaptureError.NoMicrophone, "no input device");
        h.Capture.Result = new AudioCaptureResult(0, TimeSpan.Zero, []);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Handle(HotkeyIntent.Finalize); // a quick tap-and-release while the device opens

        h.Elapse(TimeSpan.FromSeconds(1));
        h.WaitUntil(() => h.State is Failed or Done);

        Assert.Equal(new Failed(DictationFailure.NoMicrophone), h.State);
        h.WaitUntil(() => h.Discarded.Count > 0);
        Assert.Equal(0, h.Transcription.Calls);
    }

    [Fact]
    public void A_stop_that_fails_is_judged_by_its_own_session_audio()
    {
        using var h = new CoordinatorHarness();
        h.Capture.StopDelay = TimeSpan.FromMilliseconds(300);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        var first = h.Coordinator.ActiveSessionFolder!;
        // Twenty seconds of audio on disk for the first session.
        File.WriteAllBytes(WhisperJot.Core.Storage.FileLayout.AudioPcm(first), new byte[20 * WhisperJot.Core.Storage.FileLayout.SampleRate * 2]);
        h.Handle(HotkeyIntent.Finalize);
        h.Handle(HotkeyIntent.Cancel); // Esc during the drain
        h.Capture.StopError = new AudioCaptureException(AudioCaptureError.EngineFailed, "the device vanished");
        h.Handle(HotkeyIntent.Begin); // the next press owns the current session now
        h.Pump();

        h.Elapse(TimeSpan.FromSeconds(1));
        h.WaitUntil(() => h.Updates.Any(meta => meta.Status == SessionStatus.Cancelled));

        // Long enough to keep: estimated from its own file, not the new one's.
        Assert.True(Directory.Exists(first));
    }

    [Fact]
    public void A_failed_start_discards_the_folder_only_once_the_engine_has_let_go_of_the_audio()
    {
        using var h = new CoordinatorHarness();
        h.Capture.StartError = new AudioCaptureException(AudioCaptureError.EngineFailed, "the mic did not start");
        h.Capture.StopDelay = TimeSpan.FromMilliseconds(200); // the device is still draining
        var recordings = Path.Combine(h.Sandbox, "recordings");
        h.Handle(HotkeyIntent.Begin);
        h.Pump();

        // The real engine still has audio.pcm open here, and Windows refuses to
        // delete an open file: the folder would survive with a "recording"
        // meta.json for the next launch to "recover".
        Assert.Equal(1, h.Capture.StopCount);
        Assert.Empty(h.Discarded);
        Assert.Single(Directory.GetDirectories(recordings));

        h.WaitUntil(() => h.Discarded.Count == 1);

        Assert.Empty(Directory.GetDirectories(recordings));
    }

    [Fact]
    public void Microphone_access_off_says_where_to_turn_it_on()
    {
        using var h = new CoordinatorHarness();
        h.Capture.StartError = new AudioCaptureException(AudioCaptureError.AccessDenied, "denied");
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        Assert.Equal(new Failed(DictationFailure.Audio), h.State);
        Assert.Equal(DictationCoordinator.MicrophoneAccessHint, h.Coordinator.CoachingHint);
    }

    [Fact]
    public void A_session_folder_failure_is_storage_not_the_mic()
    {
        using var h = new CoordinatorHarness(rootIsAFile: true);
        Assert.False(h.Handle(HotkeyIntent.Begin));
        Assert.Equal(new Failed(DictationFailure.Storage), h.State);
        Assert.Null(h.Coordinator.ActiveSessionFolder);
        h.Pump();
        Assert.False(h.Capture.Started); // no mic without somewhere to put the audio
    }

    [Fact]
    public void A_mid_recording_write_failure_tells_the_user_and_keeps_what_was_captured()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Capture.RaiseWriteFailed();
        h.Pump();
        Assert.Equal("Disk problem — dictating what was captured", h.Coordinator.CoachingHint);
        h.Settle();
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
        Assert.Equal("disk_write", h.Updates[^1].ErrorCode);
    }

    [Fact]
    public void An_engine_death_finalizes_with_the_partial_audio()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Capture.RaiseEngineDied("The microphone was disconnected");
        h.Pump();
        Assert.Equal("The microphone was disconnected — dictating what was captured", h.Coordinator.CoachingHint);
        h.Settle();
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
        Assert.Equal("engine_died", h.Updates[^1].ErrorCode);
    }

    /// <summary>The last level before the engine died still reads as speech; nobody is left to hear.</summary>
    [Fact]
    public void A_dead_engine_is_not_waited_for()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Capture.RaiseLevel(0.9f);
        h.Pump();
        h.Capture.RaiseEngineDied("The microphone was disconnected");
        h.Elapse(TimeSpan.FromSeconds(0.2));
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
    }

    [Fact]
    public void A_microphone_that_stops_reporting_is_quiet_not_still_talking()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Capture.RaiseLevel(0.9f);
        h.Pump();
        h.Handle(HotkeyIntent.Finalize);
        h.Elapse(TimeSpan.FromSeconds(1));
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
    }

    [Fact]
    public void An_engine_event_from_a_previous_session_cannot_finalize_this_one()
    {
        using var h = new CoordinatorHarness();
        var first = h.Capture;
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Handle(HotkeyIntent.Cancel);
        h.Pump();

        h.Capture = new FakeCapture(h.Time);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        first.RaiseWriteFailed();
        h.Pump();
        Assert.Equal(new Recording(false), h.State);
    }

    [Fact]
    public void The_recording_cap_finalizes_with_a_warning_first()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Time.Advance(DictationCoordinator.RecordingWarn);
        h.Pump();
        Assert.Equal("One minute left — 10-minute limit", h.Coordinator.CoachingHint);
        Assert.Equal(new Recording(false), h.State);
        h.Time.Advance(DictationCoordinator.RecordingCap - DictationCoordinator.RecordingWarn);
        h.Settle();
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
        Assert.Equal(1, h.Capture.StopCount);
    }

    // Termination

    [Fact]
    public void Quitting_mid_recording_persists_the_recording_without_uploading()
    {
        using var h = new CoordinatorHarness();
        h.Capture.Result = Seconds(5);
        h.Capture.StopDelay = TimeSpan.FromMilliseconds(50); // a real device drain
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        var folder = h.Coordinator.ActiveSessionFolder!;
        Assert.True(h.Coordinator.NeedsTerminationGrace);

        h.RunToCompletion(h.Coordinator.PrepareForTerminationAsync);

        Assert.Equal(1, h.Capture.StopCount); // the file is closed before the app dies
        var meta = CoordinatorHarness.ReadMeta(folder);
        Assert.Equal(SessionStatus.Recorded, meta?.Status); // the recovery scanner picks it up
        Assert.Equal(5, meta?.AudioDurationSeconds);
        Assert.Null(h.Inserter.InsertedText); // never type into whatever is in front while quitting
        Assert.Equal(0, h.Transcription.Calls);
        Assert.False(h.Coordinator.NeedsTerminationGrace);
    }

    [Fact]
    public void Quitting_waits_for_a_pending_cancel_teardown()
    {
        using var h = new CoordinatorHarness();
        h.Capture.Result = Seconds(60);
        h.Capture.StopDelay = TimeSpan.FromMilliseconds(50);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        var folder = h.Coordinator.ActiveSessionFolder!;
        h.Handle(HotkeyIntent.Cancel);
        Assert.True(h.Coordinator.NeedsTerminationGrace); // the long cancel is not written yet

        h.RunToCompletion(h.Coordinator.PrepareForTerminationAsync);
        Assert.Equal(SessionStatus.Cancelled, CoordinatorHarness.ReadMeta(folder)?.Status);
    }

    [Fact]
    public void Quitting_waits_for_the_folder_a_failed_start_leaves_behind()
    {
        using var h = new CoordinatorHarness();
        h.Capture.StartError = new AudioCaptureException(AudioCaptureError.EngineFailed, "the mic did not start");
        h.Capture.StopDelay = TimeSpan.FromMilliseconds(50);
        var recordings = Path.Combine(h.Sandbox, "recordings");
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        Assert.True(h.Coordinator.NeedsTerminationGrace); // the empty folder is not gone yet

        h.RunToCompletion(h.Coordinator.PrepareForTerminationAsync);

        // Left behind, it would be the next launch's most recent interrupted
        // session: an empty upload, and a real interruption demoted to Retry.
        Assert.Empty(Directory.GetDirectories(recordings));
    }

    [Fact]
    public void Quitting_while_idle_needs_no_grace()
    {
        using var h = new CoordinatorHarness();
        Assert.False(h.Coordinator.NeedsTerminationGrace);
        h.RunToCompletion(h.Coordinator.PrepareForTerminationAsync);
        Assert.Equal(new Idle(), h.State);
    }

    // Transcription failures

    [Theory]
    [InlineData(TranscriptionErrorKind.Auth, DictationFailure.Auth, "auth")]
    [InlineData(TranscriptionErrorKind.BadRequest, DictationFailure.BadRequest, "bad_request")]
    [InlineData(TranscriptionErrorKind.RateLimitedDaily, DictationFailure.QuotaExhausted, "quota")]
    [InlineData(TranscriptionErrorKind.Timeout, DictationFailure.Timeout, "timeout")]
    public void A_transcription_failure_ends_in_its_own_failure(TranscriptionErrorKind kind, DictationFailure failure, string code)
    {
        using var h = new CoordinatorHarness();
        h.Transcription.Error = new TranscriptionException(kind);
        h.Handle(HotkeyIntent.Begin);
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(new Failed(failure), h.State);
        Assert.Equal(SessionStatus.Failed, h.Updates[^1].Status);
        Assert.Equal(code, h.Updates[^1].ErrorCode);
    }

    [Fact]
    public void Offline_queues_the_recording_instead_of_failing()
    {
        using var h = new CoordinatorHarness();
        h.Transcription.Error = new TranscriptionException(TranscriptionErrorKind.Offline);
        h.Handle(HotkeyIntent.Begin);
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(new Done(DictationOutcome.QueuedForRetry), h.State);
        Assert.Equal(SessionStatus.QueuedForRetry, h.Updates[^1].Status);
        Assert.Equal("offline", h.Updates[^1].ErrorCode);
    }

    [Fact]
    public void An_unexpected_exception_is_a_network_failure_not_a_crash()
    {
        using var h = new CoordinatorHarness(transcriptionOverride: new ThrowingTranscription());
        h.Handle(HotkeyIntent.Begin);
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(new Failed(DictationFailure.Network), h.State);
        Assert.Equal("unknown", h.Updates[^1].ErrorCode);
    }

    // Esc in flight keeps long recordings

    /// <summary>
    /// Pressing the key while the last one is still in flight used to do nothing
    /// at all — the user spoke a whole sentence into a dictation that was never
    /// recording, and nothing said why.
    /// </summary>
    [Fact]
    public void A_key_press_while_the_last_one_is_still_working_says_so()
    {
        using var h = new CoordinatorHarness();
        h.Transcription.Delay = TimeSpan.FromSeconds(2);
        h.Capture.Result = Seconds(60);
        h.Handle(HotkeyIntent.Begin);
        h.Handle(HotkeyIntent.Finalize);
        h.Pump();
        Assert.Equal(new Transcribing(), h.State);

        h.Handle(HotkeyIntent.Begin);

        Assert.Equal(new Transcribing(), h.State); // the session in flight is untouched
        Assert.Equal("Still transcribing the last one — one moment", h.Coordinator.CoachingHint);
    }

    /// <summary>
    /// The other half of the same rule: once the last one has ENDED, the next key
    /// press is a new dictation, straight from the terminal state.
    /// </summary>
    [Fact]
    public void A_key_press_after_a_finished_dictation_starts_the_next_one()
    {
        using var h = new CoordinatorHarness();
        h.Capture.Result = Seconds(60);
        h.Handle(HotkeyIntent.Begin);
        h.Handle(HotkeyIntent.Finalize);
        h.Pump();
        Assert.True(h.State.IsTerminal);

        h.Handle(HotkeyIntent.Begin);

        Assert.Equal(new Warming(), h.State);
        Assert.Null(h.Coordinator.CoachingHint);
    }

    [Fact]
    public void Esc_while_transcribing_keeps_a_long_recording()
    {
        using var h = new CoordinatorHarness();
        h.Transcription.Delay = TimeSpan.FromSeconds(2); // still in flight when Esc lands
        h.Capture.Result = Seconds(60);
        h.Handle(HotkeyIntent.Begin);
        h.Handle(HotkeyIntent.Finalize);
        h.Pump();
        Assert.Equal(new Transcribing(), h.State);

        h.Handle(HotkeyIntent.Cancel);
        Assert.Equal(new Cancelled(), h.State);
        Assert.Empty(h.Discarded);
        Assert.Equal(SessionStatus.Cancelled, h.Updates[^1].Status);
        Assert.Equal(60, h.Updates[^1].AudioDurationSeconds);

        h.Elapse(TimeSpan.FromSeconds(3));
        Assert.Null(h.Inserter.InsertedText); // the cancelled request never reaches the cursor
    }

    [Fact]
    public void Esc_while_transcribing_still_discards_a_short_recording()
    {
        using var h = new CoordinatorHarness();
        h.Transcription.Delay = TimeSpan.FromSeconds(2);
        h.Capture.Result = Seconds(3);
        h.Handle(HotkeyIntent.Begin);
        h.Handle(HotkeyIntent.Finalize);
        h.Handle(HotkeyIntent.Cancel);
        Assert.Equal(new Cancelled(), h.State);
        // Still finalizing when Esc landed: the decision waits for the engine's real duration.
        h.WaitUntil(() => h.Discarded.Count > 0);
        Assert.Single(h.Discarded);
    }

    [Fact]
    public void Esc_while_finalizing_keeps_a_long_recording()
    {
        using var h = new CoordinatorHarness();
        h.Capture.Result = Seconds(60);
        h.Capture.StopDelay = TimeSpan.FromMilliseconds(100); // still draining when Esc lands
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Handle(HotkeyIntent.Finalize);
        Assert.Equal(new Finalizing(), h.State);
        h.Handle(HotkeyIntent.Cancel);
        Assert.Equal(new Cancelled(), h.State);

        h.WaitUntil(() => h.Updates.Count > 0 && h.Updates[^1].Status == SessionStatus.Cancelled);
        Assert.Empty(h.Discarded);
        Assert.Equal(60, h.Updates[^1].AudioDurationSeconds);
        Assert.Null(h.Inserter.InsertedText);
        Assert.Equal(new Cancelled(), h.State); // the late finalize must not resurrect the session
    }

    [Fact]
    public void Esc_while_finalizing_still_discards_a_short_recording()
    {
        using var h = new CoordinatorHarness();
        h.Capture.Result = Seconds(3);
        h.Capture.StopDelay = TimeSpan.FromMilliseconds(100);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Handle(HotkeyIntent.Finalize);
        h.Handle(HotkeyIntent.Cancel);
        h.WaitUntil(() => h.Discarded.Count > 0);
        Assert.Single(h.Discarded);
        Assert.Null(h.Inserter.InsertedText);
    }

    // Late continuations never touch the next session

    [Fact]
    public void A_late_cancel_teardown_does_not_touch_the_next_session()
    {
        using var h = new CoordinatorHarness();
        h.Capture.StopDelay = TimeSpan.FromMilliseconds(150);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        var first = h.Coordinator.ActiveSessionFolder!;
        h.Handle(HotkeyIntent.Cancel); // short: discarded once its slow stop returns

        h.Capture = new FakeCapture(h.Time); // the next press gets a fresh engine
        Assert.True(h.Handle(HotkeyIntent.Begin));
        h.Pump();
        Assert.Equal(new Recording(false), h.State);
        var second = h.Coordinator.ActiveSessionFolder!;
        Assert.NotEqual(first, second);

        h.WaitUntil(() => h.Discarded.Count > 0);
        h.Elapse(TimeSpan.FromMilliseconds(50));
        Assert.Single(h.Discarded);
        Assert.False(Directory.Exists(first)); // the first short cancel is discarded
        Assert.True(Directory.Exists(second)); // the second keeps its folder
        Assert.Equal(second, h.Coordinator.ActiveSessionFolder);

        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
    }

    [Fact]
    public void A_late_finalize_after_a_cancel_does_not_hijack_the_next_session()
    {
        using var h = new CoordinatorHarness();
        h.Transcription.Result = new TranscriptionResult("A", "A", "test");
        h.Capture.Result = Seconds(60);
        h.Capture.StopDelay = TimeSpan.FromMilliseconds(150);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Handle(HotkeyIntent.Finalize); // the first stop is in flight…
        h.Handle(HotkeyIntent.Cancel);   // …and Esc lands during it

        h.Capture = new FakeCapture(h.Time);
        Assert.True(h.Handle(HotkeyIntent.Begin));
        h.Pump();
        var second = h.Coordinator.ActiveSessionFolder!;

        h.Elapse(TimeSpan.FromMilliseconds(300)); // the first stop has long returned
        Assert.Equal(new Recording(false), h.State);
        Assert.Null(h.Inserter.InsertedText);
        var meta = CoordinatorHarness.ReadMeta(second);
        Assert.Equal(SessionStatus.Recording, meta?.Status);
        Assert.Null(meta?.AudioDurationSeconds);
    }

    [Fact]
    public void A_second_finalize_while_in_flight_is_ignored()
    {
        using var h = new CoordinatorHarness();
        h.Transcription.Delay = TimeSpan.FromMilliseconds(60);
        h.Handle(HotkeyIntent.Begin);
        h.Handle(HotkeyIntent.Finalize);
        h.Pump();
        Assert.Equal(new Transcribing(), h.State);
        h.Handle(HotkeyIntent.Finalize); // a double-click on the pill's stop
        Assert.Equal(new Transcribing(), h.State);
        h.Pump();
        Assert.Equal(1, h.Capture.StopCount);

        h.Settle();
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
        Assert.DoesNotContain(h.Updates, meta => meta.Status == SessionStatus.Failed);
    }

    // Context-sensitive chords and taps

    [Fact]
    public void An_accidental_chord_finalizes_a_hands_free_session()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Handle(HotkeyIntent.LockIn);
        h.Pump();
        Assert.Equal(new Recording(true), h.State);
        h.Handle(HotkeyIntent.AbortAccidental);
        h.Settle();
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
    }

    [Fact]
    public void An_accidental_chord_still_cancels_its_own_young_session()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Handle(HotkeyIntent.AbortAccidental);
        Assert.Equal(new Cancelled(), h.State);
    }

    [Fact]
    public void An_accidental_chord_is_ignored_while_in_flight()
    {
        using var h = new CoordinatorHarness();
        h.Transcription.Delay = TimeSpan.FromMilliseconds(60);
        h.Handle(HotkeyIntent.Begin);
        h.Handle(HotkeyIntent.Finalize);
        h.Handle(HotkeyIntent.AbortAccidental);
        h.Pump();
        Assert.Equal(new Transcribing(), h.State); // the transcript is sacred
        h.Settle();
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
    }

    [Fact]
    public void Cancel_stops_the_capture()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Handle(HotkeyIntent.Cancel);
        Assert.Equal(new Cancelled(), h.State); // feedback is immediate, teardown is not
        h.Pump();
        Assert.Equal(1, h.Capture.StopCount);
        Assert.Null(h.Inserter.InsertedText);
    }

    [Fact]
    public void A_short_tap_cancels_and_coaches()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Handle(HotkeyIntent.ShortTapHint);
        Assert.Equal(new Cancelled(), h.State);
        Assert.Equal(DictationCoordinator.CoachTip, h.Coordinator.CoachingHint);
    }

    [Fact]
    public void A_tap_during_transcription_does_not_cancel_it()
    {
        using var h = new CoordinatorHarness();
        h.Transcription.Delay = TimeSpan.FromMilliseconds(60);
        h.Handle(HotkeyIntent.Begin);
        h.Handle(HotkeyIntent.Finalize);
        Assert.False(h.Handle(HotkeyIntent.Begin)); // ignored: a session is active
        h.Handle(HotkeyIntent.ShortTapHint);      // must not cancel
        h.Settle();
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
        Assert.Equal("clean", h.Inserter.InsertedText);
    }

    [Fact]
    public void A_tap_stops_a_UI_started_hands_free_session()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Handle(HotkeyIntent.LockIn);
        h.Pump();
        h.Handle(HotkeyIntent.ShortTapHint);
        h.Settle();
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
    }

    [Fact]
    public void A_stray_cancel_after_completion_changes_nothing()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        h.Handle(HotkeyIntent.Cancel);
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
    }

    [Fact]
    public void A_refused_begin_shows_why_and_starts_nothing()
    {
        using var h = new CoordinatorHarness(beginRefusal: "A password field has focus");
        Assert.False(h.Handle(HotkeyIntent.Begin));
        Assert.Equal(new Idle(), h.State);
        Assert.Equal("A password field has focus", h.Coordinator.CoachingHint);
        Assert.False(Directory.Exists(h.Sandbox));
    }

    // F18: a password field is never recorded, uploaded or stored

    [Fact]
    public void A_password_field_found_at_key_down_cancels_and_discards_even_a_long_recording()
    {
        var verdict = new TaskCompletionSource<bool>();
        using var h = new CoordinatorHarness(secureFieldProbe: (_, _) => verdict.Task);
        h.Capture.Result = Seconds(60);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        Assert.Equal(new Recording(false), h.State);

        verdict.SetResult(true); // the check answers while the user is speaking
        h.Pump();
        Assert.Equal(new Cancelled(), h.State);
        Assert.Equal("Can't dictate into a password field", h.Coordinator.CoachingHint);
        h.WaitUntil(() => h.Discarded.Count > 0);
        Assert.Single(h.Discarded);
        Assert.Equal(0, h.Transcription.Calls);
        Assert.DoesNotContain(h.Updates, meta => meta.Status == SessionStatus.Cancelled);
    }

    [Fact]
    public void A_password_verdict_after_key_up_still_stops_the_upload_and_discards()
    {
        // A slow app answers after a short dictation's key-up.
        var verdict = new TaskCompletionSource<bool>();
        using var h = new CoordinatorHarness(secureFieldProbe: (_, _) => verdict.Task);
        h.Capture.Result = Seconds(30);
        h.Transcription.Delay = TimeSpan.FromSeconds(5);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Handle(HotkeyIntent.Finalize);
        h.WaitUntil(() => h.State is Transcribing);
        Assert.IsType<Transcribing>(h.State);
        Assert.Equal(0, h.Transcription.Calls);

        verdict.SetResult(true);
        h.Pump();

        Assert.Equal(new Cancelled(), h.State);
        h.WaitUntil(() => h.Discarded.Count > 0);
        Assert.Null(h.Inserter.InsertedText);
        Assert.DoesNotContain(h.Updates, meta => meta.Status == SessionStatus.Cancelled);
    }

    [Fact]
    public void A_failing_password_check_does_not_stop_the_dictation()
    {
        using var h = new CoordinatorHarness(secureFieldProbe: (_, _) => Task.FromException<bool>(new InvalidOperationException("UIA")));
        h.Handle(HotkeyIntent.Begin);
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
    }

    // Silence is judged by energy, not duration (F9a vs F9b)

    [Fact]
    public void A_quiet_long_hold_with_an_empty_transcript_is_no_speech()
    {
        using var h = new CoordinatorHarness();
        h.Transcription.Error = new TranscriptionException(TranscriptionErrorKind.EmptyTranscript);
        h.Handle(HotkeyIntent.Begin);
        h.Capture.Result = Seconds(3, peak: 0.01f);
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(new Done(DictationOutcome.Silent), h.State);
    }

    [Fact]
    public void The_speech_detectors_no_is_believed_however_loud_the_recording()
    {
        using var h = new CoordinatorHarness();
        h.Transcription.Error = new TranscriptionException(TranscriptionErrorKind.NoSpeech);
        h.Handle(HotkeyIntent.Begin);
        h.Capture.Result = Seconds(3, peak: 0.6f);
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(new Done(DictationOutcome.Silent), h.State);
    }

    [Theory]
    [InlineData(1.0, 0.6f)] // a loud one-second "Hi!" that came back empty
    [InlineData(3.0, 0.5f)]
    public void Speech_energy_with_an_empty_transcript_is_a_retryable_failure(double seconds, float peak)
    {
        using var h = new CoordinatorHarness();
        h.Transcription.Error = new TranscriptionException(TranscriptionErrorKind.EmptyTranscript);
        h.Handle(HotkeyIntent.Begin);
        h.Capture.Result = Seconds(seconds, peak);
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(new Failed(DictationFailure.Validation), h.State);
    }

    [Theory]
    [InlineData(InsertionOutcome.FellBackToClipboard, DictationOutcome.CopiedToClipboard, SessionStatus.CopiedToClipboard)]
    [InlineData(InsertionOutcome.FrontmostChanged, DictationOutcome.AwaitingChip, SessionStatus.AwaitingChip)]
    [InlineData(InsertionOutcome.BlockedSecureField, DictationOutcome.HeldForSecureField, SessionStatus.HeldSecure)]
    public void Each_insertion_outcome_is_recorded(InsertionOutcome insertion, DictationOutcome outcome, SessionStatus status)
    {
        using var h = new CoordinatorHarness();
        h.Inserter.Outcome = insertion;
        h.Handle(HotkeyIntent.Begin);
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(new Done(outcome), h.State);
        Assert.Equal(status, h.Updates[^1].Status);
    }

    [Fact]
    public void A_begin_while_active_is_ignored()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        var before = h.State;
        Assert.False(h.Handle(HotkeyIntent.Begin));
        Assert.Equal(before, h.State);
    }

    [Fact]
    public void A_new_session_starts_after_completion()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        Assert.Equal(new Recording(false), h.State);
    }

    [Fact]
    public void Meta_on_disk_tracks_the_session()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        var folder = h.Coordinator.ActiveSessionFolder!;
        Assert.Equal(SessionStatus.Recording, CoordinatorHarness.ReadMeta(folder)?.Status);
        Assert.Empty(h.Updates); // History lists a session once it has audio

        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        var meta = CoordinatorHarness.ReadMeta(folder);
        Assert.Equal(SessionStatus.Inserted, meta?.Status);
        Assert.Equal("raw", meta?.RawTranscript);
        Assert.Equal("clean", meta?.CleanedTranscript);
        Assert.Equal(1, meta?.AudioDurationSeconds);
    }

    private sealed class ThrowingTranscription : ITranscriptionService
    {
        public Task<TranscriptionResult> TranscribeAsync(
            string pcmPath, TimeSpan duration, DictationContext context, CancellationToken cancellationToken) =>
            throw new InvalidOperationException("a bug in the service");
    }
}
