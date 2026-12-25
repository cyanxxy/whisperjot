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

import XCTest
@testable import JotCore

/// The arithmetic that decides whether a recording is kept or destroyed.
/// `AudioCaptureEngine` had no tests at all; this is the part of it that most
/// deserved them, which is why the curve was extracted into a pure type.
final class AudioLevelCurveTests: XCTestCase {

    /// Six dictations of one afternoon recorded the same peak to the last
    /// digit, because the curve stopped where the meter does.
    func testLoudSpeechKeepsItsOwnLoudnessAndOnlyTheMeterStops() {
        XCTAssertEqual(AudioLevelCurve.dBFS(fromLevel: 1.0), -20.8, accuracy: 0.1)
        let loud = AudioLevelCurve.level(fromRMS: 0.316) // −10 dBFS
        XCTAssertEqual(AudioLevelCurve.dBFS(fromLevel: loud), -10, accuracy: 0.1)
        XCTAssertEqual(AudioLevelCurve.meter(loud), 1)
        XCTAssertEqual(AudioLevelCurve.meter(0.4), 0.4)
    }

    func testLevelAndRMSRoundTrip() {
        for level in [Float(0.01), 0.06, 0.08, 0.25, 0.5, 0.99, 2.5] {
            let back = AudioLevelCurve.level(fromRMS: AudioLevelCurve.rms(fromLevel: level))
            XCTAssertEqual(back, level, accuracy: 0.0005, "round trip failed at \(level)")
        }
    }

    /// Digital silence must be a finite number, not −∞: the estimator averages
    /// these and one infinity would poison the floor for the whole session.
    func testSilenceIsFiniteAndFloored() {
        XCTAssertEqual(AudioLevelCurve.level(fromRMS: 0), 0)
        XCTAssertEqual(AudioLevelCurve.dBFS(fromLevel: 0), AudioLevelCurve.floorDBFS)
        XCTAssertTrue(AudioLevelCurve.dBFS(fromLevel: 0).isFinite)
    }

    func testLevelIsMonotonicInRMS() {
        var previous: Float = -1
        for step in 0...100 {
            let level = AudioLevelCurve.level(fromRMS: Float(step) / 400)
            XCTAssertGreaterThanOrEqual(level, previous)
            previous = level
        }
    }
}
