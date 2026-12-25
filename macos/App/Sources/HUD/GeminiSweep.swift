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

/// The Gemini gradient sweeping once across text, then settling into ink.
///
/// This is the moment the live transcript stops being a guess: the interim text
/// the model was revising is replaced by its finished, formatted answer, and the
/// sweep is what says "that just changed, and something did it on purpose"
/// without a spinner or a label.
///
/// Ported from the landing page's four-stop gradient: 260% of the text's width,
/// over 1.5s on cubic-bezier(.3,.5,.2,1). It starts and ends clear of the text, so
/// the ink takes on color and gives it back with no jump at either end.
///
/// **This is the only place the Gemini gradient appears** — in the app as on the
/// site. It reads as a signal precisely because nothing else uses it; spend it
/// twice and it becomes decoration.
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
    private static let duration: TimeInterval = 1.5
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
            withAnimation(.timingCurve(0.3, 0.5, 0.2, 1.0, duration: Self.duration)) {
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
