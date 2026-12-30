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

/// Mark the removed words, then close the gaps around the final text.
struct CorrectionView: View {

    let segments: [TranscriptDiff.Segment]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var marked = false
    @State private var collapsed = false

    var body: some View {
        // The row keeps its natural width so the cut runs have a real width to
        // collapse FROM — .fixedSize is what makes the close-up animate at all.
        // But natural width on a long sentence is wider than the pill, and
        // without a clip it draws straight out over the surface and past it.
        // So: let the row size itself, then clip it to the pill and anchor it
        // trailing, which keeps the newest words visible exactly like
        // .truncationMode(.head) does for the plain text.
        row
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .clipped()
            // Softens the left edge so the sentence looks like it continues
            // rather than being chopped mid-letter.
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.06),
                        .init(color: .black, location: 1),
                    ],
                    startPoint: .leading, endPoint: .trailing
                )
            )
    }

    private var row: some View {
        HStack(spacing: 0) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                if segment.isCut {
                    Text(segment.text)
                        .foregroundStyle(marked ? JotUI.Colors.cutInk : JotUI.Colors.onSurfaceVariant)
                        .strikethrough(marked, color: JotUI.Colors.cutInk)
                        // Collapsing horizontally is what makes the sentence
                        // close up. Fading alone would leave a hole where the
                        // words were.
                        .fixedSize()
                        .frame(maxWidth: collapsed ? 0 : nil)
                        .opacity(collapsed ? 0 : 1)
                        .clipped()
                } else {
                    Text(segment.text)
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                        .fixedSize()
                }
            }
        }
        .font(JotUI.TypeScale.labelSmall())
        .lineLimit(1)
        .onAppear { run() }
        // VoiceOver gets the finished sentence once, not a sequence of edits.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(segments.filter { !$0.isCut }.map(\.text).joined())
    }

    private func run() {
        guard !reduceMotion else {
            // The edit still reads — it simply does not animate.
            marked = true
            collapsed = true
            return
        }
        withAnimation(JotMotion.defaultEffects) { marked = true }
        // The hold is the second beat's own delay: one transaction, nothing
        // scheduled to outlive the view if the pill moves on first.
        withAnimation(.easeInOut(duration: JotMotion.Correction.collapse).delay(JotMotion.Correction.markHold)) {
            collapsed = true
        }
    }
}
