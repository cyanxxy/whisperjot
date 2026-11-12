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

namespace WhisperJot.Core.Hotkey;

/// <summary>Keeps the hotkey grammar and the coordinator agreeing about whether a session exists.</summary>
public static class HotkeySessionSync
{
    /// <summary>
    /// The coordinator refused the grammar's begin. Should the press be dropped?
    /// Normally yes: the press armed a phantom session, and a Space-lock on it
    /// would strand the grammar locked and eat the next dictation. The exception
    /// is a UI-started hands-free recording (or one still warming with its lock
    /// latched): the grammar never saw it begin, so this press is the user's stop
    /// gesture, and its release must still be classified.
    /// </summary>
    public static bool ShouldResetGrammar(DictationState afterRefusedBeginIn, bool handsFreePending = false) =>
        afterRefusedBeginIn switch
        {
            DictationState.Recording { Locked: true } => false,
            DictationState.Warming when handsFreePending => false,
            _ => true,
        };

    /// <summary>
    /// Did the coordinator just stop capturing, so whatever the grammar still
    /// holds (a Space-lock, an open double-tap window) is stale? <paramref name="live"/>
    /// is the coordinator's state now: a late "recording → finalizing" notice
    /// must not tear down a new session that is already warming.
    /// </summary>
    public static bool ShouldEndGrammarSession(DictationState from, DictationState to, DictationState live) =>
        IsCapturing(from) && !IsCapturing(to) && !IsCapturing(live);

    /// <summary>
    /// Should Esc be claimed for a session the grammar is not tracking? Only
    /// when a cancel would do something: the state table has no cancel while
    /// inserting (the text exists), and an Esc swallowed then does nothing at
    /// all while the app in front never sees it.
    /// </summary>
    public static bool EscCancels(DictationState state) =>
        DictationStateMachine.Transition(state, new DictationEvent.Cancel()) is not null;

    private static bool IsCapturing(DictationState state) => state is DictationState.Warming or DictationState.Recording;
}
