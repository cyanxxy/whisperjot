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

/// One sweep when a live guess becomes final without a removal to show.
struct GeminiSweep: ViewModifier {

    /// Changing this value runs the sweep once.
    let trigger: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The trigger whose sweep has run. Naming it, rather than a "sweeping" flag,
    /// means a sweep that ends late cannot take down the one that replaced it.
    @State private var finished: String?

    func body(content: Content) -> some View {
        content
            .overlay {
                if !reduceMotion, !trigger.isEmpty, trigger != finished {
                    SweepBand { finished = trigger }
                        .id(trigger)
                        .mask(content)
                        .allowsHitTesting(false)
                }
            }
            .onChange(of: trigger) { _, newValue in
                // The next dictation may say the same words again.
                if newValue.isEmpty { finished = nil }
            }
    }
}

/// The moving gradient. Its own view so it is on screen at the start of the
/// sweep before the animation moves it: animating in the same update that
/// inserts it would insert it already at the end.
private struct SweepBand: View {
    let onFinished: () -> Void

    /// The shimmer stops with blue repeated at the end so the sweep enters and
    /// leaves on the same color.
    private static let stops: [Color] = JotUI.Colors.aiShimmer + [JotUI.Colors.gBlue]
    /// 260% of the text's width, so only part of the gradient is over the glyphs
    /// at any instant — that is what makes it read as a sweep rather than a
    /// color change.
    private static let widthRatio: CGFloat = 2.6

    @State private var swept = false

    var body: some View {
        GeometryReader { proxy in
            LinearGradient(colors: Self.stops, startPoint: .leading, endPoint: .trailing)
                .frame(width: proxy.size.width * Self.widthRatio)
                .offset(x: proxy.size.width * (swept ? 1 : -Self.widthRatio))
        }
        .onAppear {
            withAnimation(.easeInOut(duration: JotMotion.Correction.sweep)) {
                swept = true
            } completion: {
                onFinished()
            }
        }
    }
}

extension View {
    /// Sweeps the Gemini gradient across this view once whenever `trigger`
    /// changes to a non-empty value.
    func geminiSweep(trigger: String) -> some View {
        modifier(GeminiSweep(trigger: trigger))
    }
}
