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

/// M3 motion tokens mapped to SwiftUI springs (response ≈ 2π/√stiffness,
/// dampingFraction = M3 damping ratio). Contract: docs/design/experience.md §0.
///
/// Hard rules:
///  - SPATIAL springs move/resize/morph things (overshoot allowed).
///  - EFFECTS springs (damping 1.0) fade/recolor things — NEVER bounce opacity or color.
///  - Expressive springs are reserved for hero moments: pill appear, lock, success,
///    onboarding celebration.
enum JotMotion {
    enum Setup {
        static let repairDelay: Swift.Duration = .seconds(10)
        static let keyHold: Swift.Duration = .milliseconds(700)
        static let speaking: Swift.Duration = .milliseconds(1_600)
        static let keyRelease: Swift.Duration = .milliseconds(1_100)
    }

    // Standard spatial (damping 0.9)
    static let fastSpatial = Animation.spring(response: 0.17, dampingFraction: 0.9)
    static let defaultSpatial = Animation.spring(response: 0.24, dampingFraction: 0.9)

    // Effects (damping 1.0) — fades & color, no bounce
    static let fastEffects = Animation.spring(response: 0.10, dampingFraction: 1.0)
    static let defaultEffects = Animation.spring(response: 0.16, dampingFraction: 1.0)

    // M3 Expressive spatial (visible overshoot; hero moments only)
    static let expressiveFastSpatial = Animation.spring(response: 0.22, dampingFraction: 0.6)
    static let expressiveDefaultSpatial = Animation.spring(response: 0.32, dampingFraction: 0.8)

    // Bezier token for non-spring entry curves (250–400ms)
    static func emphasizedDecelerate(_ duration: Double = 0.3) -> Animation {
        .timingCurve(0.05, 0.7, 0.1, 1.0, duration: duration)
    }

    // Durations (md.sys.motion.duration)
    enum Duration {
        static let short3 = 0.15
        static let medium1 = 0.25
    }

    /// Reduce Motion: every spatial spring becomes this crossfade (§8).
    static let reducedMotion = Animation.linear(duration: Duration.short3)

    /// Press feedback — the M3E "shape morph": the control squeezes while the
    /// pointer is down, on `.fastSpatial`, and springs back on release.
    enum Press {
        static let scale: CGFloat = 0.92
    }

    /// A setup step arriving: quick, no overshoot.
    static let stepEntrance = emphasizedDecelerate(Duration.medium1)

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
