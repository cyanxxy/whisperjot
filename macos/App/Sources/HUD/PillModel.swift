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
import JotCore
import Observation

/// The pill's semantic state — a pure projection of coordinator state
/// (experience spec owns all timing/lifecycle; critic reconciliation #7).
enum PillState: Equatable {
    case hidden
    case idleDot
    case listening(locked: Bool)
    case processing
    case success(words: Int?)
    /// Neutral informational chip (coaching hint, copied-to-clipboard, offline…).
    case notice(String, locked: Bool = false)
    /// Error styling: errorContainer surface + "saved to History" framing.
    case error(String)
    /// "Learned 'Kubernetes'" with an Undo button (§4.3). `more` counts the
    /// other words the same check learned; Undo removes them all.
    case learned(term: String, more: Int)
}

/// `@Observable`, not `ObservableObject`, because `level` and `elapsed` change
/// every frame while recording: an `ObservableObject` publishes the object, so
/// each meter sample invalidated every view watching the pill, while
/// observation tracks the fields a view actually read — the waveform redraws on
/// `level`, the timer on `elapsed`, and neither on the other's traffic.
@MainActor
@Observable
final class PillModel {
    var state: PillState = .idleDot
    var level: Float = 0
    var elapsed: TimeInterval = 0
    /// Still-working slow state (>3s in processing — TimeoutPolicy.slowStateUI).
    var slow = false
    /// Live mode's speculative transcript, shown while the user speaks. Display
    /// only: this is a guess the model is still revising, and it is never what
    /// gets inserted.
    var partial: String = ""
    /// Changes once per dictation, when the finished transcript replaces the
    /// running guess. Drives the Gemini sweep.
    var corrected: String = ""
    /// The kept/cut runs to animate. Empty means show plain text.
    var correction: [TranscriptDiff.Segment] = []

    /// Direct UI callbacks wired by `DictationController`.
    var onStop: (() -> Void)?
    var onDotTap: (() -> Void)?
    var onUndoLearned: (() -> Void)?
}
