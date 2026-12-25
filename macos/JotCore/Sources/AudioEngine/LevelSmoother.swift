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

import Foundation

/// Fast-attack, slow-release smoothing for the pill's waveform bars.
///
/// The feel was tuned as "this much of the gap per 60Hz frame", but the pill
/// draws at 24fps, where a fixed step per frame made the bars fall two and a
/// half times slower than designed. Stepping by elapsed time keeps the feel the
/// same at any frame rate.
public struct LevelSmoother {
    private static let attack = 0.38
    private static let release = 0.09
    private static let tunedFrameRate = 60.0

    public private(set) var values: [Double]
    private var lastTime: TimeInterval?

    public init(count: Int) {
        values = Array(repeating: 0, count: count)
    }

    /// Moves every value towards its target for the time since the last call.
    /// A redraw at the same instant moves nothing.
    public mutating func step(toward targets: [Double], at time: TimeInterval) {
        let elapsed = max(0, time - (lastTime ?? time - 1 / Self.tunedFrameRate))
        lastTime = time
        for (index, target) in zip(values.indices, targets) {
            let perFrame = target > values[index] ? Self.attack : Self.release
            values[index] += (target - values[index]) * (1 - pow(1 - perFrame, elapsed * Self.tunedFrameRate))
        }
    }
}
