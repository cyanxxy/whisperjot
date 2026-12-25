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

using WhisperJot.Core.Session;

namespace WhisperJot.Core.Presentation;

/// <summary>The short sounds that confirm a dictation without looking at the pill.</summary>
public enum Earcon
{
    /// <summary>Recording began.</summary>
    Start,
    /// <summary>The microphone closed.</summary>
    Stop,
    /// <summary>Hands-free locked in.</summary>
    Lock,
    /// <summary>The text landed (or is ready to paste).</summary>
    Success,
    /// <summary>A deliberate cancel.</summary>
    Cancel,
    /// <summary>Something failed.</summary>
    Error,
}

/// <summary>Which earcon a state change plays, with the macOS app's rules.</summary>
public static class EarconCues
{
    /// <summary>Accidental short taps stay silent; a deliberate cancel gets the soft cue.</summary>
    public static readonly TimeSpan SilentCancelWindow = TimeSpan.FromSeconds(0.5);

    /// <summary>The earcon for <paramref name="previous"/> → <paramref name="current"/>, if any.</summary>
    /// <param name="previous">The state before the change.</param>
    /// <param name="current">The state now.</param>
    /// <param name="sessionAge">How long ago the session began.</param>
    public static Earcon? For(DictationState previous, DictationState current, TimeSpan sessionAge) =>
        (previous, current) switch
        {
            (_, DictationState.Warming) => Earcon.Start,
            (DictationState.Recording { Locked: false } or DictationState.Warming, DictationState.Recording { Locked: true }) => Earcon.Lock,
            // Once the microphone is closed, not at key-up: there it was recorded over the last
            // word and, through speakers, read as the user still talking.
            (DictationState.Finalizing, DictationState.Transcribing or DictationState.Done { Outcome: DictationOutcome.Silent }) => Earcon.Stop,
            (_, DictationState.Done { Outcome: DictationOutcome.Inserted or DictationOutcome.CopiedToClipboard }) => Earcon.Success,
            (_, DictationState.Cancelled) when sessionAge > SilentCancelWindow => Earcon.Cancel,
            (_, DictationState.Failed) => Earcon.Error,
            _ => null,
        };
}
