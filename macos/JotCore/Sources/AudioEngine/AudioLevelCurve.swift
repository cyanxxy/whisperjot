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

/// The one definition of Jot's mic level, and its inverse.
///
/// `level = pow(rms * 11, 0.65)` — a compressive curve so quiet speech lands
/// mid-range instead of hugging the floor. It lives here, alone and tested, because every "did they speak?"
/// decision in the pipeline is arithmetic on its output: `silencePeakThreshold`
/// discards whole recordings, `trailingSpeechThreshold` decides whether the last
/// word is captured. A wrong constant here loses words silently.
///
/// Close speech is louder than `rms = 1/gain` (≈ −20.8 dBFS) and goes past 1.
/// Only the meter stops there (`meter`): clipped here, every loud dictation
/// recorded the same peak, and a loud voice in a loud room measured as no
/// voice at all.
public enum AudioLevelCurve {
    public static let gain: Float = 11
    public static let exponent: Float = 0.65

    /// The bottom of the scale — quieter than any real microphone, used so a
    /// digital-silence buffer has a finite dB value instead of −∞.
    public static let floorDBFS: Double = -120

    /// RMS (0…1 linear) → Jot level (0…≈4.8).
    public static func level(fromRMS rms: Float) -> Float {
        guard rms > 0 else { return 0 }
        return pow(rms * gain, exponent)
    }

    /// Jot level → RMS, the exact inverse.
    public static func rms(fromLevel level: Float) -> Float {
        guard level > 0 else { return 0 }
        return pow(level, 1 / exponent) / gain
    }

    /// Jot level → dBFS. This is the space the noise-floor estimator works in:
    /// dB is where "6 dB above the room" is a meaningful sentence and
    /// "0.02 above the room" is not.
    public static func dBFS(fromLevel level: Float) -> Double {
        let linear = rms(fromLevel: level)
        guard linear > 0 else { return floorDBFS }
        return max(floorDBFS, 20 * log10(Double(linear)))
    }

    /// What the waveform draws: full height from ≈ −20.8 dBFS up.
    public static func meter(_ level: Float) -> Float { min(1, level) }
}
