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
using static WhisperJot.Core.Session.DictationState;

namespace WhisperJot.Core.Tests.Presentation;

public sealed class EarconCuesTests
{
    private static readonly TimeSpan Long = TimeSpan.FromSeconds(3);

    [Fact]
    public void A_dictation_sounds_start_stop_success()
    {
        Assert.Equal(Earcon.Start, EarconCues.For(new Idle(), new Warming(), TimeSpan.Zero));
        Assert.Null(EarconCues.For(new Warming(), new Recording(false), Long));
        // The microphone is still open while finalizing: a sound there would be recorded.
        Assert.Null(EarconCues.For(new Recording(false), new Finalizing(), Long));
        Assert.Equal(Earcon.Stop, EarconCues.For(new Finalizing(), new Transcribing(), Long));
        Assert.Equal(Earcon.Stop, EarconCues.For(new Finalizing(), new Done(DictationOutcome.Silent), Long));
        Assert.Equal(Earcon.Success, EarconCues.For(new Inserting(), new Done(DictationOutcome.Inserted), Long));
        Assert.Equal(Earcon.Success, EarconCues.For(new Inserting(), new Done(DictationOutcome.CopiedToClipboard), Long));
    }

    [Fact]
    public void Locking_hands_free_has_its_own_cue()
    {
        Assert.Equal(Earcon.Lock, EarconCues.For(new Recording(false), new Recording(true), Long));
        Assert.Equal(Earcon.Lock, EarconCues.For(new Warming(), new Recording(true), Long));
    }

    [Fact]
    public void A_quick_accidental_tap_is_silent_but_a_deliberate_cancel_is_not()
    {
        Assert.Null(EarconCues.For(new Warming(), new Cancelled(), TimeSpan.FromSeconds(0.2)));
        Assert.Equal(Earcon.Cancel, EarconCues.For(new Recording(false), new Cancelled(), Long));
    }

    [Fact]
    public void Failures_sound_and_quiet_outcomes_do_not()
    {
        Assert.Equal(Earcon.Error, EarconCues.For(new Transcribing(), new Failed(DictationFailure.Network), Long));
        Assert.Null(EarconCues.For(new Transcribing(), new Done(DictationOutcome.Silent), Long));
        Assert.Null(EarconCues.For(new Transcribing(), new Done(DictationOutcome.QueuedForRetry), Long));
    }
}
