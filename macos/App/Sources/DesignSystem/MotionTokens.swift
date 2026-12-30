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

import SwiftUI

/// SwiftUI Animation.smooth and .snappy, checked 2026-12-30.
/// Reserve bounce for the start of recording and the practice celebration.
enum JotMotion {
    enum Setup {
        static let repairDelay: Swift.Duration = .seconds(10)
        static let keyHold: Swift.Duration = .milliseconds(700)
        static let speaking: Swift.Duration = .milliseconds(1_600)
        static let keyRelease: Swift.Duration = .milliseconds(1_100)
    }

    static let fastSpatial = Animation.smooth(duration: 0.17)
    static let defaultSpatial = Animation.smooth(duration: 0.24)
    static let recordingStart = Animation.snappy(duration: 0.26)
    static let celebration = Animation.snappy(duration: 0.32)

    static let fastEffects = Animation.easeOut(duration: 0.10)
    static let defaultEffects = Animation.easeOut(duration: 0.16)
    static let stepEntrance = Animation.easeOut(duration: 0.25)
    static let errorShake = Animation.timingCurve(0.36, 0.07, 0.19, 0.97, duration: 0.25)

    /// Only for opacity changes. Disable layout animations under Reduce Motion.
    static let reducedMotion = Animation.linear(duration: 0.15)

    enum Press {
        static let scale: CGFloat = 0.92
    }

    enum Correction {
        static let sweep: TimeInterval = 0.55
        static let markHold: TimeInterval = 0.45
        static let collapse: TimeInterval = 0.22
        static let editHold = markHold + collapse + 0.18
    }

    enum Waveform {
        static let frameInterval: TimeInterval = 1.0 / 24.0
        static let sweep: TimeInterval = 1.6
    }

    /// The Welcome example: speech arrives by the word, typing by the character.
    enum Demo {
        static let word: Swift.Duration = .milliseconds(150)
        static let thinking: Swift.Duration = .milliseconds(450)
        static let character: Swift.Duration = .milliseconds(22)
        static let reading: Swift.Duration = .milliseconds(2400)
    }

    /// Onboarding celebration (§5 S7): how long the confetti flies.
    static let confettiDuration: TimeInterval = 1.4

    /// Accidental taps shorter than this (or exactly as long) cancel silently.
    static let silentCancelWindow: Swift.Duration = .milliseconds(500)

    /// How long a transient pill message stays up, in seconds.
    enum Dwell {
        static let missingWords: TimeInterval = 5.0
        /// "Learned 'X' · Undo": long enough to reach the button, short enough
        /// not to sit over the user's work.
        static let learnedToast: TimeInterval = 3.0
        /// The confirmation after Undo.
        static let undoConfirmation: TimeInterval = 2.0
    }
}
