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
import JotCore

/// Every state draws its surface with the same glass ID inside one
/// GlassEffectContainer, so a state change MORPHS one piece of glass — dot into
/// pill, pill into the success circle — instead of crossfading two surfaces.
struct PillView: View {
    let model: PillModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var glass

    var body: some View {
        GlassEffectContainer {
            content
        }
        .animation(stateAnimation, value: model.state)
        // States with real controls (Dictate dot, Stop button) must expose
        // their children or VoiceOver users can't stop a locked recording.
        .accessibilityElement(children: hasInteractiveControls ? .contain : .ignore)
        .accessibilityLabel(accessibilityDescription)
        // The pill is a non-activating panel VoiceOver never focuses, so a
        // label change alone is silent. Each state announces itself (§8); the
        // resting states do not — "ready" after every dictation is noise.
        .onChange(of: model.state) { _, newState in
            switch newState {
            case .hidden, .idleDot: break
            default: AccessibilityNotification.Announcement(accessibilityDescription).post()
            }
        }
        // SwiftUI onChange and AccessibilityNotification.Announcement, checked
        // 2026-12-27. The slow threshold doesn't change the processing state.
        .onChange(of: model.slow) { _, slow in
            if slow, model.state == .processing {
                AccessibilityNotification.Announcement(Self.slowMessage).post()
            }
        }
    }

    private static let slowMessage = "Still working…"

    private var hasInteractiveControls: Bool {
        switch model.state {
        case .idleDot, .listening(locked: true), .notice(_, locked: true), .learned: return true
        default: return false
        }
    }

    private var stateAnimation: Animation {
        if reduceMotion { return JotMotion.reducedMotion }
        switch model.state {
        case .listening: return JotMotion.recordingStart
        case .error: return JotMotion.fastEffects
        default: return JotMotion.defaultSpatial
        }
    }

    private var withinState: Animation? {
        reduceMotion ? nil : JotMotion.defaultSpatial
    }

    /// Content that appears or changes inside a state fades; it never springs.
    private var effects: Animation? {
        reduceMotion ? nil : JotMotion.defaultEffects
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .hidden:
            EmptyView()

        case .idleDot:
            IdleDotView(glass: glass, onTap: { model.onDotTap?() })
                .padding(.vertical, 20) // stable panel hit area

        case .listening(let locked):
            pillSurface(width: model.partial.isEmpty ? (locked ? 268 : 200) : JotUI.Pill.previewWidth) {
                HStack(spacing: JotUI.Spacing.s) {
                    if locked {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                        timer
                    } else if showsTimer {
                        timer.transition(.opacity)
                    }
                    WaveformView(model: model, processing: false)
                    if !model.partial.isEmpty {
                        partialText
                    }
                    if locked {
                        stopButton
                    }
                }
                .animation(effects, value: showsTimer)
            }
            .animation(withinState, value: model.partial.isEmpty)

        case .processing:
            let compactWidth = model.slow ? JotUI.Pill.slowProcessingWidth : JotUI.Pill.processingWidth
            let width = model.partial.isEmpty ? compactWidth : JotUI.Pill.previewWidth
            pillSurface(width: width) {
                HStack(spacing: JotUI.Spacing.s) {
                    WaveformView(model: model, processing: true)
                    if model.slow {
                        // Reserve space for the status even with a long live preview.
                        Text(Self.slowMessage)
                            .font(JotUI.TypeScale.label())
                            .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                            .fixedSize()
                            .transition(.opacity)
                    }
                    if !model.partial.isEmpty {
                        if let correction = model.correction, !correction.segments.isEmpty {
                            CorrectionView(segments: correction.segments)
                                .id(correction.text)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        } else {
                            partialText
                        }
                    }
                }
            }
            // A late first preview changes width independently of the slow timer.
            .animation(withinState, value: width)
            .animation(effects, value: model.slow)

        case .success(let words):
            successBadge(words: words)

        case .notice(let message, let locked):
            messageSurface {
                HStack(spacing: JotUI.Spacing.s) {
                    Text(message)
                        .font(JotUI.TypeScale.label())
                        .foregroundStyle(JotUI.Colors.onSurface)
                        .lineLimit(JotUI.Pill.messageLineLimit)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, JotUI.Spacing.xxs)
                    if locked { stopButton }
                }
            }

        case .error(let message):
            errorChip(message: message)

        case .learned(let term, let more):
            learnedToast(term: term, more: more)
        }
    }

    // MARK: - Pieces

    private var partialText: some View {
        Text(model.partial)
            .font(JotUI.TypeScale.labelSmall())
            .foregroundStyle(JotUI.Colors.onSurfaceVariant)
            .lineLimit(1)
            .truncationMode(.head) // newest words matter most
            .frame(maxWidth: .infinity, alignment: .trailing)
            .animation(nil, value: model.partial)
            .accessibilityHidden(true) // VoiceOver must not read a moving guess
            .geminiSweep(trigger: model.correction?.text ?? "")
    }

    /// Borderless Liquid Glass capsule clipped to its own shape so overflowing
    /// text can never draw past the glass edge.
    private func pillSurface<Content: View>(
        width: CGFloat?,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(.horizontal, JotUI.Spacing.m)
            .frame(width: width, height: JotUI.Pill.height)
            .frame(maxWidth: width == nil ? JotUI.Pill.maxWidth : nil)
            .clipShape(Capsule())
            .gtGlassCapsule(morphingIn: glass)
            // A pill that changes width in place would still slide its edges
            // under Reduce Motion, however short the curve.
            .transaction { if reduceMotion { $0.animation = nil } }
    }

    /// Notices and error chips: hug short text, wrap long text to two lines
    /// inside the max width, then ellipsize. One line with fixedSize used to
    /// let a long notice centre itself wider than the pill and lose both ends
    /// to the clip — and an error chip, which wasn't clipped at all, painted
    /// straight past its glass.
    private func messageSurface<Content: View>(
        tint: Color? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        WidthCap(maxWidth: JotUI.Pill.maxWidth) {
            content()
                .padding(.horizontal, JotUI.Spacing.m)
                .padding(.vertical, JotUI.Spacing.xs)
                .frame(minHeight: JotUI.Pill.height)
        }
        .clipShape(Capsule())
        .gtGlassCapsule(tint: tint, morphingIn: glass)
    }

    private var showsTimer: Bool {
        model.elapsed >= JotUI.Pill.timerAppearsAfter
    }

    private var timer: some View {
        Text(timerText)
            .font(JotUI.TypeScale.numeric())
            .foregroundStyle(JotUI.Colors.onSurfaceVariant)
            // Digits roll over instead of cutting: the one thing that changes
            // every second should not flicker.
            .contentTransition(reduceMotion ? .identity : .numericText())
            .animation(effects, value: timerText)
    }

    private var stopButton: some View {
        Button {
            model.onStop?()
        } label: {
            RoundedRectangle(cornerRadius: JotUI.Pill.stopIconRadius)
                .fill(JotUI.Colors.onPrimary)
                .frame(width: JotUI.Pill.stopIconSize, height: JotUI.Pill.stopIconSize)
                .frame(width: JotUI.Pill.stopButtonSize, height: JotUI.Pill.stopButtonSize)
        }
        .buttonStyle(StopButtonStyle())
        .accessibilityLabel("Stop dictation and insert text")
    }

    private func successBadge(words: Int?) -> some View {
        VStack(spacing: JotUI.Spacing.xxs) {
            SuccessCheck()
                .frame(width: JotUI.Pill.height, height: JotUI.Pill.height)
                .gtGlassCircle(morphingIn: glass)
            if let words, words > 20 {
                Text("\(words) words")
                    .font(JotUI.TypeScale.labelSmall())
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant)
            }
        }
        .transition(.opacity)
    }

    /// Same surface as a notice, plus the one control that makes it safe to
    /// learn by default: undo, right where the claim is made.
    private func learnedToast(term: String, more: Int) -> some View {
        pillSurface(width: nil) {
            HStack(spacing: JotUI.Spacing.xs) {
                Image(systemName: "sparkles")
                    .font(JotUI.TypeScale.label())
                    .foregroundStyle(JotUI.Colors.primary)
                    // Bounces as the toast lands, and again if another word is
                    // learned while it is still up.
                    .symbolEffect(.bounce, options: .nonRepeating, value: reduceMotion ? "" : term)
                    .fixedSize()
                    .accessibilityHidden(true)
                Text(more > 0 ? "Learned \u{2018}\(term)\u{2019} and \(more) more" : "Learned \u{2018}\(term)\u{2019}")
                    .font(JotUI.TypeScale.label())
                    .foregroundStyle(JotUI.Colors.onSurface)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button("Undo") {
                    model.onUndoLearned?()
                }
                .buttonStyle(.plain)
                .font(JotUI.TypeScale.label())
                .foregroundStyle(JotUI.Colors.primary)
                .fixedSize()
                .layoutPriority(1)
                .accessibilityLabel(more == 0
                    ? "Undo dictionary changes for \(term)"
                    : "Undo changes to \(more + 1) dictionary entries")
            }
            .padding(.horizontal, JotUI.Spacing.xxs)
        }
    }

    private func errorChip(message: String) -> some View {
        messageSurface(tint: JotUI.Colors.errorContainer) {
            HStack(spacing: JotUI.Spacing.xs) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(JotUI.Colors.onErrorContainer)
                Text(message)
                    .font(JotUI.TypeScale.label())
                    .foregroundStyle(JotUI.Colors.onErrorContainer)
                    .lineLimit(JotUI.Pill.messageLineLimit)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
            }
        }
        .modifier(ShakeEffect(shakes: reduceMotion ? 0 : 3))
    }

    private var timerText: String {
        let seconds = Int(model.elapsed.components.seconds)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private var accessibilityDescription: String {
        switch model.state {
        case .hidden, .idleDot: return "\(AppIdentity.displayName) — ready"
        case .listening(true): return "Listening — hands-free locked"
        case .listening(false): return "Listening"
        case .processing: return model.slow ? Self.slowMessage : "Processing"
        case .success(let words): return "Inserted\(words.map { " \($0) words" } ?? "")"
        case .notice(let message, _): return message
        case .error(let message): return "Error — \(message)"
        case .learned(let term, let more):
            return more == 0 ? "Learned \(term)" : "Learned \(term) and \(more) more"
        }
    }
}

// MARK: - Idle dot (the invitation)

/// Keep the same glass surface as the label fades in on hover.
private struct IdleDotView: View {
    /// The pill's glass namespace: pressing fn morphs this capsule into the
    /// listening pill rather than swapping it out.
    let glass: Namespace.ID
    let onTap: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: JotUI.Spacing.xs) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(JotUI.Colors.gBlue)
                Text("Dictate")
                    .font(JotUI.TypeScale.label())
                    .foregroundStyle(JotUI.Colors.onSurface)
                    .fixedSize()
            }
            .opacity(hovering ? 1 : 0)
            .animation(reduceMotion ? JotMotion.reducedMotion : JotMotion.fastEffects, value: hovering)
            .frame(
                width: hovering ? JotUI.Pill.hoverSize.width : JotUI.Pill.idleSize.width,
                height: hovering ? JotUI.Pill.hoverSize.height : JotUI.Pill.idleSize.height
            )
            .clipShape(Capsule())
            .background(
                Capsule()
                    .fill(JotUI.Colors.onSurfaceVariant.opacity(hovering ? 0.04 : 0.18))
            )
            .gtGlassCapsule(morphingIn: glass)
            .contentShape(Capsule().scale(hovering ? 1.2 : 2.4)) // generous hit + hover target
            // Under Reduce Motion the capsule changes size at once and only the
            // label above fades.
            .animation(reduceMotion ? nil : JotMotion.defaultSpatial, value: hovering)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Start hands-free dictation")
        .accessibilityLabel("Start hands-free dictation")
    }
}

// MARK: - Glass surface

/// The one glass ID every pill state shares, so the container morphs between them.
private let pillGlassID = "pill"

/// Joins a surface to the shared glass. Under Reduce Motion one state's glass
/// fades into the next instead of changing shape.
private struct PillGlassMorph: ViewModifier {
    let namespace: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .glassEffectID(pillGlassID, in: namespace)
            .glassEffectTransition(reduceMotion ? .materialize : .matchedGeometry)
    }
}

extension View {
    /// Borderless Liquid Glass capsule — the glass edge is the only edge.
    func gtGlassCapsule(tint: Color? = nil) -> some View {
        glassEffect(tint.map { .regular.tint($0.opacity(0.85)) } ?? .regular, in: .capsule)
    }

    /// A pill surface: the same glass, matched across states in `namespace`.
    fileprivate func gtGlassCapsule(tint: Color? = nil, morphingIn namespace: Namespace.ID) -> some View {
        gtGlassCapsule(tint: tint).modifier(PillGlassMorph(namespace: namespace))
    }

    fileprivate func gtGlassCircle(morphingIn namespace: Namespace.ID) -> some View {
        glassEffect(.regular, in: .circle).modifier(PillGlassMorph(namespace: namespace))
    }
}

// MARK: - Layout

/// Proposes at most `maxWidth` to its content and then takes the content's own
/// size. `.frame(maxWidth:)` can't do this: given a wider proposal it grows to
/// the maximum, so a two-word notice sat in a 560pt capsule.
private struct WidthCap: Layout {
    var maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let width = min(proposal.width ?? maxWidth, maxWidth)
        return child.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center,
            proposal: ProposedViewSize(bounds.size)
        )
    }
}

// MARK: - Effects

/// The one deliberately non-M3 gesture: a subtle ±4pt horizontal shake on error.
private struct ShakeEffect: ViewModifier {
    var shakes: Int
    @State private var animating = false

    func body(content: Content) -> some View {
        content
            .modifier(ShakeGeometry(travel: 4, shakes: CGFloat(shakes), progress: animating ? 1 : 0))
            .onAppear {
                withAnimation(JotMotion.errorShake) {
                    animating = true
                }
            }
    }
}

private struct ShakeGeometry: GeometryEffect {
    var travel: CGFloat
    var shakes: CGFloat
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(
            translationX: travel * sin(progress * .pi * shakes * 2), y: 0
        ))
    }
}

/// The stop control's press feedback (§1.3 locked): the primary circle
/// squeezes and squares off while the pointer is down, on `.fastSpatial`.
/// ButtonStyle is where SwiftUI exposes the pressed state without a gesture
/// that would compete with the click.
private struct StopButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        configuration.label
            .background(
                RoundedRectangle(
                    cornerRadius: pressed && !reduceMotion ? JotUI.Pill.stopButtonPressedRadius : JotUI.Pill.stopButtonSize / 2,
                    style: .continuous
                )
                .fill(JotUI.Colors.primary)
            )
            .scaleEffect(pressed && !reduceMotion ? JotMotion.Press.scale : 1)
            .opacity(pressed && reduceMotion ? JotUI.StateLayer.pressed : 1)
            .animation(reduceMotion ? JotMotion.reducedMotion : JotMotion.fastSpatial, value: pressed)
    }
}

/// The glass already morphs into a circle. Keep the mark legible throughout.
private struct SuccessCheck: View {
    var body: some View {
        CheckmarkShape()
            .stroke(
                JotUI.Colors.success,
                style: StrokeStyle(lineWidth: JotUI.Pill.checkStroke, lineCap: .round, lineJoin: .round)
            )
            .frame(width: JotUI.Pill.checkSize, height: JotUI.Pill.checkSize)
    }
}

private struct CheckmarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + rect.width * 0.05, y: rect.midY + rect.height * 0.1))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.38, y: rect.maxY - rect.height * 0.12))
        path.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.02, y: rect.minY + rect.height * 0.15))
        return path
    }
}
