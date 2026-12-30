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
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Session;
using WhisperJot.Core.Storage;
using static WhisperJot.Core.Session.DictationState;

namespace WhisperJot.Core.Tests.Session;

public sealed class CaptureReliabilityTests
{
    [Fact]
    public void A_failed_stop_uses_the_saved_audio_and_warns_about_the_tail()
    {
        using var h = new CoordinatorHarness();
        h.Capture.StopError = new AudioCaptureException("The device vanished during stop.");
        var warnings = new List<MissingWords>();
        h.Coordinator.WordsMissing += (_, e) => warnings.Add(e.Why);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        var folder = h.Coordinator.ActiveSessionFolder!;
        File.WriteAllBytes(FileLayout.AudioPcm(folder), new byte[FileLayout.PcmBytesPerSecond]);
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(1, h.Capture.StopCount);
        Assert.Equal(1, h.Transcription.Calls);
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
        Assert.Equal([1.0], CoordinatorHarness.ReadMeta(folder)!.GapMarkers);
        Assert.Equal([MissingWords.MicrophoneDroppedOut], warnings);
    }

    [Theory]
    [InlineData(true, true)]
    [InlineData(true, false)]
    [InlineData(false, true)]
    [InlineData(false, false)]
    public void The_first_terminal_notice_ends_capture_once_even_before_start_returns(bool disk, bool locked)
    {
        foreach (var early in new[] { false, true })
        {
            foreach (var audio in new[] { false, true })
            {
                using var h = new CoordinatorHarness();
                var warnings = new List<MissingWords>();
                h.Coordinator.WordsMissing += (_, e) => warnings.Add(e.Why);
                h.Capture.StartDelay = TimeSpan.FromMilliseconds(100);
                if (!audio)
                {
                    h.Capture.Result = new AudioCaptureResult(0, TimeSpan.Zero, []);
                }
                h.Handle(HotkeyIntent.Begin);
                h.Pump();
                if (locked)
                {
                    h.Handle(HotkeyIntent.LockIn);
                }
                if (!early)
                {
                    h.WaitUntil(() => h.State is Recording);
                    Assert.Equal(new Recording(locked), h.State);
                }
                if (disk)
                {
                    h.Capture.RaiseWriteFailed();
                    h.Capture.RaiseEngineDied("disconnected");
                }
                else
                {
                    h.Capture.RaiseEngineDied("disconnected");
                    h.Capture.RaiseWriteFailed();
                }
                h.Pump();
                if (early)
                {
                    Assert.IsType<Finalizing>(h.State);
                }
                h.Settle();
                Assert.Equal(1, h.Capture.StopCount);
                Assert.Equal(audio ? 1 : 0, h.Transcription.Calls);
                Assert.Equal(disk ? "disk_write" : "engine_died", h.Updates[^1].ErrorCode);
                if (audio)
                {
                    Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
                    Assert.Equal([MissingWords.MicrophoneDroppedOut], warnings);
                }
                else
                {
                    Assert.Equal(new Failed(DictationFailure.NoAudio), h.State);
                    Assert.Empty(warnings);
                }
            }
        }
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    [InlineData(true, true)]
    public void A_zero_marker_only_warns_for_lost_input_or_an_incomplete_transcript(bool lost, bool partial)
    {
        using var h = new CoordinatorHarness();
        var warnings = new List<MissingWords>();
        h.Coordinator.WordsMissing += (_, e) => warnings.Add(e.Why);
        h.Capture.Result = h.Capture.Result with { GapMarkers = [0], LostOpeningAudio = lost };
        h.Transcription.Result = new("raw", "clean", "test", IsPartial: partial);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(new Done(DictationOutcome.Inserted), h.State);
        if (partial || lost)
        {
            Assert.Equal(partial ? MissingWords.ModelStoppedEarly : MissingWords.MicrophoneDroppedOut, Assert.Single(warnings));
        }
        else
        {
            Assert.Empty(warnings);
        }
    }
}
