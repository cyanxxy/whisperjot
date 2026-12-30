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

import JotCore
import SwiftUI

/// Live bars follow the microphone. Processing runs a continuous color sweep.
struct WaveformView: View {
    let model: PillModel
    let processing: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let barWidth: CGFloat = 6
    private static let gap: CGFloat = 4
    private static let minHeight: CGFloat = 6
    private static let maxHeight: CGFloat = 38
    /// Per-bar personality: center bar leads, neighbors follow.
    private static let weights: [CGFloat] = [0.6, 0.88, 1.0, 0.8, 0.55]
    private static let phases: [Double] = [0.0, 0.9, 1.7, 2.6, 3.4]

    /// Fast-attack / slow-release smoothing (spec §1.4), boxed in a reference
    /// type so the Canvas render loop can mutate it without touching SwiftUI state.
    private final class Meter {
        var smoother = LevelSmoother(count: 5)
    }

    @State private var meter = Meter()

    var body: some View {
        // Read here so audio updates only invalidate the meter (Apple SwiftUI,
        // Managing model data in your app, checked 2026-12-30).
        let level = processing ? 0 : model.level
        if reduceMotion {
            staticBars(level: level)
        } else {
            TimelineView(.animation(minimumInterval: JotMotion.Waveform.frameInterval)) { timeline in
                Canvas { context, size in
                    let t = timeline.date.timeIntervalSinceReferenceDate
                    drawBars(context: &context, size: size, time: t, level: level)
                }
            }
            .frame(width: totalWidth, height: Self.maxHeight)
        }
    }

    private var totalWidth: CGFloat {
        Self.barWidth * 5 + Self.gap * 4
    }

    // SwiftUI GraphicsContext.Shading.linearGradient and GradientOptions.repeat,
    // checked 2026-12-30. Matching endpoints keep the wrap invisible.
    private static let sweepGradient = AnyGradient(Gradient(colors: JotUI.Colors.brandQuad + [JotUI.Colors.gBlue]))

    private func drawBars(context: inout GraphicsContext, size: CGSize, time: Double, level: Float) {
        let ink: GraphicsContext.Shading
        if processing {
            let period = JotMotion.Waveform.sweep
            let x = size.width * time.truncatingRemainder(dividingBy: period) / period
            ink = .linearGradient(
                Self.sweepGradient,
                startPoint: CGPoint(x: x, y: 0),
                endPoint: CGPoint(x: x + size.width, y: 0),
                options: .repeat
            )
        } else {
            ink = .color(JotUI.Colors.gBlue)
            meter.smoother.step(toward: (0..<5).map { barTarget(index: $0, time: time, level: level) }, at: time)
        }
        for index in 0..<5 {
            let height = barHeight(index: index, time: time)
            let x = CGFloat(index) * (Self.barWidth + Self.gap)
            let rect = CGRect(
                x: x,
                y: (size.height - height) / 2,
                width: Self.barWidth,
                height: height
            )
            let path = Path(roundedRect: rect, cornerRadius: Self.barWidth / 2)
            context.fill(path, with: ink)
        }
    }

    private func barHeight(index: Int, time: Double) -> CGFloat {
        if processing {
            // Gentle 4-phase chase between 10 and 22pt, staggered — "thinking".
            let phase = sin(time * 2 * .pi / 1.4 + Self.phases[index])
            return 16 + phase * 6
        }
        let smoothed = CGFloat(meter.smoother.values[index])
        // Idle breathing keeps the pill alive between phrases.
        let idle = sin(time * 2 * .pi * 0.8 + Self.phases[index]) * 2
        let height = Self.minHeight + idle + smoothed * (Self.maxHeight - Self.minHeight)
        return min(Self.maxHeight, max(Self.minHeight, height))
    }

    /// Level-reactive rise with strong per-bar speech shimmer; the smoother gives
    /// it fast attack (bars leap with your voice) and slow release (they fall like
    /// a VU meter, not a strobe).
    private func barTarget(index: Int, time: Double, level: Float) -> Double {
        let shimmer = sin(time * 2 * .pi * (2.4 + Double(index) * 0.55) + Self.phases[index] * 2)
        return min(1, max(0, Double(level) * Double(Self.weights[index]) * (1 + shimmer * 0.35)))
    }

    /// Reduce Motion: static 5-bar level meter, opacity-only response.
    private func staticBars(level: Float) -> some View {
        HStack(spacing: Self.gap) {
            ForEach(0..<5, id: \.self) { index in
                RoundedRectangle(cornerRadius: Self.barWidth / 2)
                    .fill(processing ? JotUI.Colors.brandQuad[index % 4] : JotUI.Colors.gBlue)
                    .frame(
                        width: Self.barWidth,
                        height: processing ? Self.barWidth : Self.minHeight + Self.weights[index] * 14
                    )
                    .opacity(processing ? 0.8 : 0.4 + Double(level) * 0.6)
            }
        }
        .frame(height: Self.maxHeight)
    }
}
