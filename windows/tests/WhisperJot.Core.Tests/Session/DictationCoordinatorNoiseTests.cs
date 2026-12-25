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

/// <summary>The noise-aware energy gates, ported from the macOS suite.</summary>
public sealed class DictationCoordinatorNoiseTests
{
    private static readonly TimeSpan JustPastQuietStop = TimeSpan.FromMilliseconds(400);

    /// <summary>Feeds a room, plus enough separation for the session to earn a relative judgement.</summary>
    private static void HearRoom(CoordinatorHarness h, float level, float? speech = null, int samples = 12)
    {
        for (var i = 0; i < samples; i++)
        {
            h.Level(level);
        }
        if (speech is float loud)
        {
            h.Level(loud);
        }
        h.Pump();
        h.Level(level); // the room is what's playing at the moment of release
        h.Pump();
    }

    private static void Begin(CoordinatorHarness h)
    {
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
    }

    [Fact]
    public void With_the_flag_off_room_tone_holds_the_mic_open_exactly_as_on_macOS()
    {
        using var h = new CoordinatorHarness(noiseHandling: false);
        Begin(h);
        HearRoom(h, 0.15f, speech: 0.9f);
        h.Handle(HotkeyIntent.Finalize);
        h.Elapse(JustPastQuietStop);
        Assert.Equal(0, h.Capture.StopCount);

        h.Level(0.0f);
        h.Settle();
        Assert.Equal(1, h.Capture.StopCount);
    }

    [Fact]
    public void A_noisy_room_with_proven_separation_stops_at_key_up()
    {
        using var h = new CoordinatorHarness(noiseHandling: true);
        Begin(h);
        HearRoom(h, 0.15f, speech: 0.9f);
        h.Handle(HotkeyIntent.Finalize);
        h.Pump();
        // Room tone is not speech once the session knows what the room sounds like.
        Assert.Equal(1, h.Capture.StopCount);
    }

    [Fact]
    public void A_noisy_room_without_separation_still_runs_to_the_cap()
    {
        using var h = new CoordinatorHarness(noiseHandling: true);
        Begin(h);
        HearRoom(h, 0.15f); // no loud speech: separation never reached 12 dB
        h.Handle(HotkeyIntent.Finalize);
        h.Elapse(JustPastQuietStop);
        Assert.Equal(0, h.Capture.StopCount); // without proven separation the energy signal is not trusted

        h.Elapse(DictationCoordinator.TrailingCaptureCap);
        Assert.Equal(1, h.Capture.StopCount);
    }

    /// <summary>A mic's own hiss clears the absolute gate, and every model invents words for it.</summary>
    [Fact]
    public void Quiet_sound_that_never_varies_is_not_sent()
    {
        using var h = new CoordinatorHarness(noiseHandling: true);
        h.Capture.Result = new AudioCaptureResult(48_000, TimeSpan.FromSeconds(3), [], PeakLevel: 0.1f);
        Begin(h);
        HearRoom(h, 0.1f);
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(0, h.Transcription.Calls);
        Assert.Equal(new Done(DictationOutcome.Silent), h.State);
    }

    [Fact]
    public void Quiet_speech_above_a_quiet_room_is_not_discarded()
    {
        using var h = new CoordinatorHarness(noiseHandling: false);
        h.Capture.Result = new AudioCaptureResult(16_000, TimeSpan.FromSeconds(1), [], PeakLevel: 0.03f);
        Begin(h);
        HearRoom(h, 0.005f, speech: 0.03f);
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Empty(h.Discarded); // 24 dB above the room is speech, whatever the absolute peak says
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
    }

    [Fact]
    public void Soft_speech_above_a_quiet_room_with_an_empty_transcript_is_kept()
    {
        using var h = new CoordinatorHarness(noiseHandling: false);
        h.Transcription.Error = new TranscriptionException(TranscriptionErrorKind.EmptyTranscript);
        h.Capture.Result = new AudioCaptureResult(16_000, TimeSpan.FromSeconds(1), [], PeakLevel: 0.03f);
        Begin(h);
        HearRoom(h, 0.005f, speech: 0.03f);
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        // Uploaded as speech, so an empty answer is a failure, not silence.
        Assert.Empty(h.Discarded);
        Assert.Equal(new Failed(DictationFailure.Validation), h.State);
        Assert.Equal(SessionStatus.Failed, h.Updates[^1].Status);
    }

    [Fact]
    public void Unmeasured_loudness_with_an_empty_transcript_is_kept()
    {
        using var h = new CoordinatorHarness(noiseHandling: false);
        h.Transcription.Error = new TranscriptionException(TranscriptionErrorKind.EmptyTranscript);
        h.Capture.Result = new AudioCaptureResult(16_000, TimeSpan.FromSeconds(1), [], PeakLevel: 0, PeakIsTrustworthy: false);
        Begin(h);
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Empty(h.Discarded); // unknown loudness must never be read as silence
        Assert.Equal(new Failed(DictationFailure.Validation), h.State);
    }

    [Fact]
    public void Unmeasured_loudness_is_treated_as_speech()
    {
        using var h = new CoordinatorHarness(noiseHandling: false);
        h.Capture.Result = new AudioCaptureResult(16_000, TimeSpan.FromSeconds(1), [], PeakLevel: 0, PeakIsTrustworthy: false);
        Begin(h);
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Empty(h.Discarded);
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
    }

    [Fact]
    public void An_empty_transcript_in_a_loud_room_is_silence_but_keeps_the_recording()
    {
        using var h = new CoordinatorHarness(noiseHandling: true);
        h.Transcription.Error = new TranscriptionException(TranscriptionErrorKind.EmptyTranscript);
        h.Capture.Result = new AudioCaptureResult(16_000, TimeSpan.FromSeconds(1), [], PeakLevel: 0.5f);
        Begin(h);
        for (var i = 0; i < 12; i++)
        {
            h.Level(0.4f);
        }
        h.Level(0.5f);
        h.Pump();
        h.Level(0.0f); // a quiet release, so no trailing capture
        h.Pump();
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();

        Assert.Equal(new Done(DictationOutcome.Silent), h.State);
        Assert.Equal(SilenceReason.TooNoisy, h.Coordinator.LastSilenceReason);
        Assert.Empty(h.Discarded); // keep the audio: Retry must remain possible
        // The pill says "saved to History", so the row must be reachable: a
        // "silent" row is hidden from History and purged with its audio.
        Assert.Equal(SessionStatus.Failed, h.Updates[^1].Status);
        Assert.Equal("tooNoisy", h.Updates[^1].ErrorCode);
    }

    [Fact]
    public void With_the_flag_off_an_empty_transcript_in_a_loud_room_still_fails()
    {
        using var h = new CoordinatorHarness(noiseHandling: false);
        h.Transcription.Error = new TranscriptionException(TranscriptionErrorKind.EmptyTranscript);
        h.Capture.Result = new AudioCaptureResult(16_000, TimeSpan.FromSeconds(1), [], PeakLevel: 0.5f);
        Begin(h);
        for (var i = 0; i < 12; i++)
        {
            h.Level(0.4f);
        }
        h.Level(0.0f);
        h.Pump();
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.NotEqual(new Done(DictationOutcome.Silent), h.State);
    }
}
