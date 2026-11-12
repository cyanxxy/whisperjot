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

using static WhisperJot.Core.Session.DictationEvent;
using static WhisperJot.Core.Session.DictationState;

namespace WhisperJot.Core.Session;

/// <summary>
/// The pure transition function: the only place session-lifecycle rules live.
/// The full table is pinned by shared/vectors/state-machine.json, which the
/// Swift suite checks against the macOS implementation too.
/// </summary>
public static class DictationStateMachine
{
    /// <summary>
    /// The next state, or <c>null</c> for an event that is invalid or ignored in
    /// <paramref name="state"/> (stale completions, double events). Callers log
    /// and drop those.
    /// </summary>
    public static DictationState? Transition(DictationState state, DictationEvent @event) => (state, @event) switch
    {
        (Idle, HotkeyBegin) => new Warming(),

        // A terminal state is terminal for everything EXCEPT the next key
        // press. Starting the next dictation is a lifecycle rule like any
        // other, so it belongs here where the shared vector can pin it: the
        // coordinator used to assign Idle directly to get around the table's
        // refusal, which published a spurious Idle on every key press.
        (Done or Cancelled or Failed, HotkeyBegin) => new Warming(),

        (Warming, EngineStarted) => new Recording(Locked: false),
        (Warming, EngineFailed failed) => new Failed(failed.Failure),
        (Warming, Cancel or AbortAccidental) => new Cancelled(),
        // Released before the engine reported started: still a real dictation,
        // because capture runs from t=0. Finalize with whatever was captured.
        (Warming, StopRecording) => new Finalizing(),

        (Recording { Locked: false }, LockIn) => new Recording(Locked: true),
        (Recording, StopRecording) => new Finalizing(),
        (Recording, Cancel or AbortAccidental) => new Cancelled(),
        // Mid-recording engine death: whatever reached disk is preserved, and
        // finalize decides between transcribing it and surfacing the error.
        (Recording, EngineFailed) => new Finalizing(),

        (Finalizing, AudioFinalized) => new Transcribing(),
        (Finalizing, NoAudioCaptured) => new Failed(DictationFailure.NoAudio),
        // The key was up before the engine's (async) start failed: the real
        // cause, never silence.
        (Finalizing, EngineFailed failed) => new Failed(failed.Failure),
        (Finalizing, SilenceOnly) => new Done(DictationOutcome.Silent),
        (Finalizing, Cancel) => new Cancelled(),

        (Transcribing, TranscriptReady) => new Inserting(),
        // An empty transcript of a very short clip is silence, not an error (F9b).
        (Transcribing, SilenceOnly) => new Done(DictationOutcome.Silent),
        (Transcribing, TranscriptFailed failed) => new Failed(failed.Failure),
        (Transcribing, DictationEvent.QueuedForRetry) => new Done(DictationOutcome.QueuedForRetry),
        (Transcribing, Cancel) => new Cancelled(),

        // No cancel while inserting: the text exists and History has it regardless.
        (Inserting, DictationEvent.Inserted) => new Done(DictationOutcome.Inserted),
        (Inserting, InsertionFellBackToClipboard) => new Done(DictationOutcome.CopiedToClipboard),
        (Inserting, FrontmostChangedAwaitingChip) => new Done(DictationOutcome.AwaitingChip),
        (Inserting, InsertionBlockedSecure) => new Done(DictationOutcome.HeldForSecureField),

        _ => null,
    };
}
