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

import XCTest
@testable import JotCore

final class LevelSmootherTests: XCTestCase {

    private func level(after seconds: Double, fps: Double, from start: Double, toward target: Double) -> Double {
        var smoother = LevelSmoother(count: 1)
        smoother.step(toward: [start], at: 0)
        // Settle on the start level before measuring the move away from it.
        smoother.step(toward: [start], at: 100)
        for frame in 1...Int(seconds * fps) {
            smoother.step(toward: [target], at: 100 + Double(frame) / fps)
        }
        return smoother.values[0]
    }

    func testBarsMoveAtTheSameSpeedAtAnyFrameRate() {
        XCTAssertEqual(level(after: 0.25, fps: 24, from: 1, toward: 0),
                       level(after: 0.25, fps: 60, from: 1, toward: 0), accuracy: 0.001)
        XCTAssertEqual(level(after: 0.25, fps: 24, from: 0, toward: 1),
                       level(after: 0.25, fps: 60, from: 0, toward: 1), accuracy: 0.001)
    }

    func testRedrawAtTheSameInstantDoesNotMoveTheBars() {
        var smoother = LevelSmoother(count: 1)
        smoother.step(toward: [1], at: 10)
        let drawn = smoother.values
        smoother.step(toward: [1], at: 10)
        XCTAssertEqual(smoother.values, drawn)
    }
}
