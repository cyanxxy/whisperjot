// Copyright 2026 Google LLC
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

import Foundation

/// The rules for keeping the hotkey grammar in step with the session
/// coordinator. The grammar only sees keys; the coordinator also takes orders
/// from the pill, the menu, timers and the audio engine. These decide when the
/// app must correct the grammar's picture — pure, so they are tested here
/// rather than buried in DictationController.
public enum HotkeySessionSync {
    /// The coordinator refused the grammar's `.begin`. Should the press be dropped?
    ///
    /// Normally yes: the press armed a phantom session (secure field, a session
    /// already in flight) and a Space-lock on it would strand the grammar in
    /// `.locked`, eating the next dictation. The exception is a UI-started
    /// hands-free recording (pill dot, menu): the grammar never saw that session
    /// begin, so this press IS the user's stop gesture. Keep it — its release
    /// classifies as `.shortTapHint` (tap) or `.finalize` (hold), and the
    /// coordinator turns both into a finalize for a locked recording. Resetting
    /// it left the release with nothing to say, and fn could never stop the
    /// session the README says it stops.
    ///
    /// `handsFreePending` (`DictationCoordinator.isHandsFreePending`) covers
    /// the same session a beat earlier — still `.warming`, its lock-in latched
    /// until the engine reports started. A Bluetooth mic can hold it there for
    /// hundreds of ms, and a stop pressed then was dropped the same way.
    public static func shouldResetGrammar(
        afterRefusedBeginIn state: DictationState, handsFreePending: Bool = false
    ) -> Bool {
        if case .recording(locked: true) = state { return false }
        if state == .warming, handsFreePending { return false }
        return true
    }

    /// Did the coordinator just stop capturing, so whatever the grammar still
    /// holds (a Space-lock, an open double-tap window) is stale?
    ///
    /// `previous` → `state` is the transition the app observed; `live` is the
    /// coordinator's state right now. State delivery to the app is async, so by
    /// the time an old "recording → finalizing" arrives a NEW session may already
    /// be warming — `live` stops that late notice from tearing down the new
    /// session's grammar.
    public static func shouldEndGrammarSession(
        from previous: DictationState, to state: DictationState, live: DictationState
    ) -> Bool {
        isCapturing(previous) && !isCapturing(state) && !isCapturing(live)
    }

    private static func isCapturing(_ state: DictationState) -> Bool {
        switch state {
        case .warming, .recording: return true
        default: return false
        }
    }
}
