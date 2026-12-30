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
    /// other entries affected by the same Undo action.
    case learned(term: String, more: Int)
}

/// Only the waveform reads the high-frequency level updates.
@MainActor
@Observable
final class PillModel {
    var state: PillState = .idleDot
    var level: Float = 0
    var elapsed: Duration = .zero
    /// Still-working slow state (>3s in processing — TimeoutPolicy.slowStateUI).
    var slow = false
    /// Live mode's speculative transcript, shown while the user speaks. Display
    /// only: this is a guess the model is still revising, and it is never what
    /// gets inserted.
    var partial: String = ""
    /// One final answer, including any removed words to animate.
    var correction: TranscriptDiff.Correction?

    /// Direct UI callbacks wired by `DictationController`.
    var onStop: (() -> Void)?
    var onDotTap: (() -> Void)?
    var onUndoLearned: (() -> Void)?
}
