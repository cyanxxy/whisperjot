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

/// The pill — geometry, states, and transitions per docs/design/experience.md §1.
/// Heights 48pt (full pill), state-specific widths, M3 motion tokens throughout:
/// spatial springs move things, effects springs fade things, expressive springs
/// only on hero moments (appear, lock, success).
///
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
    }

    private var hasInteractiveControls: Bool {
        switch model.state {
        case .idleDot, .listening(locked: true), .learned: return true
        default: return false
        }
    }

    /// The §1.6 transition table, keyed on where the pill is going. Body is
    /// evaluated with the NEW state before SwiftUI diffs, so the animation read
    /// here drives the change INTO that state. One expressive spring for
    /// everything made the collapse to the dot and the slide into processing
    /// wobble like hero moments; overshoot is for appear, lock and success.
    private var stateAnimation: Animation {
        if reduceMotion { return JotMotion.reducedMotion }
        switch model.state {
        case .listening(locked: true): return JotMotion.expressiveFastSpatial   // "settling in"
        case .listening: return JotMotion.expressiveDefaultSpatial              // dot inflates
        case .processing: return JotMotion.defaultSpatial
        case .success: return JotMotion.expressiveFastSpatial                   // circle morph
        case .error: return JotMotion.fastEffects                               // colour never bounces
        case .notice, .learned: return JotMotion.expressiveFastSpatial          // toast in (§7)
        case .idleDot, .hidden: return JotMotion.defaultSpatial                 // collapse
        }
    }

    /// Changes WITHIN a state (the pill widening for live words or "Still
    /// working…") are invisible to the state animation and used to snap.
    private var withinState: Animation {
        reduceMotion ? JotMotion.reducedMotion : JotMotion.defaultSpatial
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
            IdleDotView(glass: glass)
                .padding(.vertical, 20) // stable panel hit area

        case .listening(let locked):
            // Live mode: the pill grows to carry the words as they arrive. Capped
            // and tail-anchored so a long dictation scrolls rather than pushing
            // the panel past its bounds.
            pillSurface(width: model.partial.isEmpty ? (locked ? 268 : 200) : 520) {
                HStack(spacing: JotUI.Spacing.s) {
                    if locked {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                        timer
                    } else if showsTimer {
                        timer.transition(.opacity)
                    }
                    WaveformView(level: model.level, processing: false)
                    if !model.partial.isEmpty {
                        Text(model.partial)
                            .font(JotUI.TypeScale.labelSmall())
                            .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                            .lineLimit(1)
                            .truncationMode(.head) // the newest words matter most
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            // The text changes at token cadence; animating each
                            // change would make it jitter continuously.
                            .animation(nil, value: model.partial)
                            .accessibilityHidden(true) // VoiceOver must not read a moving guess
                            // Sweeps once when the finished text lands.
                            .geminiSweep(trigger: model.corrected)
                    }
                    if locked {
                        stopButton
                    }
                }
                .animation(effects, value: showsTimer)
            }
            .animation(withinState, value: model.partial.isEmpty)

        case .processing:
            // In live mode the sentence is already on screen, so keep it there.
            // Swapping it for generic bars at key-up throws away the words the
            // user just watched arrive AND removes the thing the correction is
            // about to happen to — the sweep fires on text that is no longer
            // rendered, so the moment is invisible. The batch path has no partial
            // and still gets the bars, unchanged.
            if model.partial.isEmpty {
                pillSurface(width: model.slow ? 220 : 132) {
                    HStack(spacing: JotUI.Spacing.s) {
                        WaveformView(level: 0, processing: true)
                        if model.slow {
                            Text("Still working…")
                                .font(JotUI.TypeScale.label())
                                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                                .transition(.opacity)
                        }
                    }
                }
                .animation(withinState, value: model.slow)
            } else {
                pillSurface(width: 520) {
                    HStack(spacing: JotUI.Spacing.s) {
                        // A small four-colour tick keeps "working" legible while
                        // the sentence holds its place.
                        WaveformView(level: 0, processing: true)
                            .frame(width: 34)
                        if model.correction.isEmpty {
                            Text(model.partial)
                                .font(JotUI.TypeScale.labelSmall())
                                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                                .lineLimit(1)
                                .truncationMode(.head)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .animation(nil, value: model.partial)
                                .accessibilityHidden(true)
                                .geminiSweep(trigger: model.corrected)
                        } else {
                            // The edit itself: fillers and self-corrections struck
                            // out, then closed up. Keyed on the corrected text so a
                            // second dictation restarts the beats rather than
                            // reusing the previous view's finished state.
                            CorrectionView(segments: model.correction)
                                .id(model.corrected)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    }
                }
            }

        case .success(let words):
            successBadge(words: words)

        case .notice(let message):
            messageSurface {
                Text(message)
                    .font(JotUI.TypeScale.label())
                    .foregroundStyle(JotUI.Colors.onSurface)
                    .lineLimit(JotUI.Pill.messageLineLimit)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, JotUI.Spacing.xxs)
            }

        case .error(let message):
            errorChip(message: message)

        case .learned(let term, let more):
            learnedToast(term: term, more: more)
        }
    }

    // MARK: - Pieces

    /// Liquid Glass on macOS 26+ (the pill is transient functional UI — exactly
    /// where the HIG wants glass); a plain Material-surface capsule earlier.
    /// No borders, no edge glows — the glass edge is the only edge.
    private func pillSurface<Content: View>(
        width: CGFloat?,
        tint: Color? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(.horizontal, JotUI.Spacing.m)
            .frame(width: width, height: 48)
            .frame(maxWidth: width == nil ? 560 : nil)
            // Content is clipped to the capsule, not merely framed by it. A frame
            // constrains layout but does not stop a child drawing outside it, so
            // a line of text wider than the pill painted straight across the
            // surface and past its edge. Every state gets this, not just the one
            // that happened to overflow first.
            .clipShape(Capsule())
            .gtGlassCapsule(tint: tint, morphingIn: glass)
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
            .contentTransition(.numericText())
            .animation(effects, value: timerText)
    }

    private var stopButton: some View {
        Button {
            NotificationCenter.default.post(name: .pillStopTapped, object: nil)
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
        .transition(.scale(scale: 0.6).combined(with: .opacity))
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
                    .symbolEffect(.bounce, options: .nonRepeating, value: term)
                    .fixedSize()
                    .accessibilityHidden(true)
                Text(more > 0 ? "Learned \u{2018}\(term)\u{2019} and \(more) more" : "Learned \u{2018}\(term)\u{2019}")
                    .font(JotUI.TypeScale.label())
                    .foregroundStyle(JotUI.Colors.onSurface)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button("Undo") {
                    NotificationCenter.default.post(name: .pillUndoLearnedTapped, object: nil)
                }
                .buttonStyle(.plain)
                .font(JotUI.TypeScale.label())
                .foregroundStyle(JotUI.Colors.primary)
                .fixedSize()
                .layoutPriority(1)
                .accessibilityLabel("Undo — remove \(term) from your dictionary")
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
        let seconds = Int(model.elapsed)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private var accessibilityDescription: String {
        switch model.state {
        case .hidden, .idleDot: return "\(AppIdentity.displayName) — ready"
        case .listening(true): return "Listening — hands-free locked"
        case .listening(false): return "Listening"
        case .processing: return "Processing"
        case .success(let words): return "Inserted\(words.map { " \($0) words" } ?? "")"
        case .notice(let message): return message
        case .error(let message): return "Error — \(message)"
        case .learned(let term, _): return "Learned \(term) — added to your dictionary"
        }
    }
}

// MARK: - Idle dot (the invitation)

/// At rest: a whisper of a capsule. On hover: the SAME capsule inflates into a
/// mini pill offering dictation — one view identity, one glass surface, so the
/// shape morphs continuously instead of cutting between two views. The content
/// blooms in a beat after the surface starts stretching (scale + blur-in), and
/// the springs are asymmetric: wobbly bloom out, calm settle back. Click starts
/// hands-free.
private struct IdleDotView: View {
    /// The pill's glass namespace: pressing fn morphs this capsule into the
    /// listening pill rather than swapping it out.
    let glass: Namespace.ID
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The goo: low damping + longer response = visible squish and overshoot.
    private static let bloom = Animation.spring(response: 0.45, dampingFraction: 0.55)
    /// The retreat: goo relaxing, no wobble.
    private static let settle = Animation.spring(response: 0.30, dampingFraction: 0.85)
    /// Content arrives after the surface is already stretching.
    private static let contentBloom = Animation.spring(response: 0.34, dampingFraction: 0.7).delay(0.05)

    var body: some View {
        Button {
            NotificationCenter.default.post(name: .pillDotTapped, object: nil)
        } label: {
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
            .scaleEffect(hovering ? 1 : 0.4)
            .blur(radius: hovering || reduceMotion ? 0 : 4)
            .animation(reduceMotion ? .linear(duration: 0.15) : (hovering ? Self.contentBloom : Self.settle), value: hovering)
            // One frame, continuously morphed — never two views.
            .frame(width: hovering ? 116 : 40, height: hovering ? 34 : 8)
            .background(
                Capsule()
                    .fill(JotUI.Colors.onSurfaceVariant.opacity(hovering ? 0.04 : 0.18))
            )
            .gtGlassCapsule(morphingIn: glass)
            .contentShape(Capsule().scale(hovering ? 1.2 : 2.4)) // generous hit + hover target
            .animation(reduceMotion ? .linear(duration: 0.15) : (hovering ? Self.bloom : Self.settle), value: hovering)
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

extension View {
    /// Borderless Liquid Glass capsule — the glass edge is the only edge.
    func gtGlassCapsule(tint: Color? = nil) -> some View {
        glassEffect(tint.map { .regular.tint($0.opacity(0.85)) } ?? .regular, in: .capsule)
    }

    /// A pill surface: the same glass, matched across states in `namespace`.
    fileprivate func gtGlassCapsule(tint: Color? = nil, morphingIn namespace: Namespace.ID) -> some View {
        gtGlassCapsule(tint: tint).glassEffectID(pillGlassID, in: namespace)
    }

    fileprivate func gtGlassCircle(morphingIn namespace: Namespace.ID) -> some View {
        glassEffect(.regular, in: .circle).glassEffectID(pillGlassID, in: namespace)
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
                withAnimation(.timingCurve(0.36, 0.07, 0.19, 0.97, duration: 0.25)) {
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
                    cornerRadius: pressed ? JotUI.Pill.stopButtonPressedRadius : JotUI.Pill.stopButtonSize / 2,
                    style: .continuous
                )
                .fill(JotUI.Colors.primary)
            )
            .scaleEffect(pressed && !reduceMotion ? JotMotion.Press.scale : 1)
            .animation(reduceMotion ? JotMotion.reducedMotion : JotMotion.fastSpatial, value: pressed)
    }
}

/// The check draws on (§1.3 success): trim 0→1 over 250ms on
/// `emphasizedDecelerate`, timed so the chime peaks as the stroke lands. The
/// mark used to be drawn complete — the trim was there and never animated.
private struct SuccessCheck: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drawn = false

    var body: some View {
        CheckmarkShape()
            .trim(from: 0, to: drawn || reduceMotion ? 1 : 0)
            .stroke(
                JotUI.Colors.success,
                style: StrokeStyle(lineWidth: JotUI.Pill.checkStroke, lineCap: .round, lineJoin: .round)
            )
            .frame(width: JotUI.Pill.checkSize, height: JotUI.Pill.checkSize)
            .onAppear {
                withAnimation(JotMotion.emphasizedDecelerate(JotMotion.Duration.medium1)) {
                    drawn = true
                }
            }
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

extension Notification.Name {
    static let pillStopTapped = Notification.Name("com.ammaar.jot.pill.stop")
    static let pillDotTapped = Notification.Name("com.ammaar.jot.pill.dot")
    static let pillUndoLearnedTapped = Notification.Name("com.ammaar.jot.pill.undo-learned")
}
