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

using WhisperJot.Core.Presentation;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using static WhisperJot.Core.Session.DictationState;

namespace WhisperJot.Core.Tests.Presentation;

public sealed class TrayStatusTests
{
    private static string Tip(DictationState state, bool hasKey = true) =>
        TrayStatus.For("WhisperJot", state, TranscriptionProvider.Gemini, hasKey);

    [Fact]
    public void An_idle_app_with_a_key_is_just_its_name()
    {
        Assert.Equal("WhisperJot", Tip(new Idle()));
    }

    [Fact]
    public void A_missing_key_is_said_where_the_user_can_still_see_it()
    {
        Assert.Equal("WhisperJot — Add your API key in Settings", Tip(new Idle(), hasKey: false));
    }

    [Fact]
    public void A_build_without_a_runtime_does_not_offer_a_download()
    {
        Assert.Contains("choose another service", TrayStatus.For("app", new Idle(), TranscriptionProvider.Parakeet,
            serviceReady: false, localEnginePresent: false), StringComparison.Ordinal);
    }

    [Fact]
    public void An_on_device_service_asks_for_its_download_never_for_a_key()
    {
        Assert.Equal("WhisperJot — Download Parakeet in Settings",
            TrayStatus.For("WhisperJot", new Idle(), TranscriptionProvider.Parakeet, serviceReady: false));
        Assert.Equal("WhisperJot",
            TrayStatus.For("WhisperJot", new Idle(), TranscriptionProvider.Parakeet, serviceReady: true));
    }

    [Fact]
    public void Warming_reads_as_recording_so_the_tip_never_lags_the_mic()
    {
        Assert.Equal("WhisperJot — Recording", Tip(new Warming()));
        Assert.Equal("WhisperJot — Recording", Tip(new Recording(false)));
    }

    [Fact]
    public void Hands_free_says_so_because_nothing_is_being_held()
    {
        Assert.Equal("WhisperJot — Recording hands-free", Tip(new Recording(true)));
    }

    [Fact]
    public void Finalizing_and_transcribing_read_the_same()
    {
        Assert.Equal("WhisperJot — Transcribing…", Tip(new Finalizing()));
        Assert.Equal("WhisperJot — Transcribing…", Tip(new Transcribing()));
    }

    [Fact]
    public void Inserting_is_its_own_step()
    {
        Assert.Equal("WhisperJot — Inserting…", Tip(new Inserting()));
    }

    [Fact]
    public void A_session_in_flight_never_shows_the_key_nudge_over_its_state()
    {
        Assert.Equal("WhisperJot — Recording", Tip(new Recording(false), hasKey: false));
        Assert.Equal("WhisperJot — Transcribing…", Tip(new Transcribing(), hasKey: false));
    }

    [Theory]
    [InlineData(DictationOutcome.Inserted)]
    [InlineData(DictationOutcome.QueuedForRetry)]
    public void A_finished_session_hands_the_message_back_to_the_pill(DictationOutcome outcome)
    {
        Assert.Equal("WhisperJot", Tip(new Done(outcome)));
    }

    [Fact]
    public void So_do_a_cancel_and_a_failure()
    {
        Assert.Equal("WhisperJot", Tip(new Cancelled()));
        Assert.Equal("WhisperJot", Tip(new Failed(DictationFailure.Network)));
    }
}
