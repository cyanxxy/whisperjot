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

import AppKit
import AVFoundation
import JotCore
import SwiftUI

/// First-launch setup: a rail that names every step, and the step itself.
///
/// Apple HIG Onboarding, Windows, Layout, Motion and Accessibility, and the
/// AppKit `NSWindow.Level` reference, checked 2026-12-30.
@MainActor
final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    private var onClosed: (() -> Void)?
    private let layout = SetupWindowLayout()
    var currentStep: OnboardingStep { layout.currentStep }
    /// The user went to System Settings for a permission and it is still off.
    private var awaitingAccess: OnboardingStep?

    convenience init(
        start: OnboardingStep,
        repair: OnboardingStep? = nil,
        microphoneCheck: MicrophoneCheck,
        onFinished: @escaping () -> Void,
        onClosed: @escaping () -> Void,
        attempt: PracticeAttempt,
        checkShortcut: @escaping (OnboardingStep, Bool) -> Bool,
        dictationKeyLive: @escaping () -> Bool = { false }
    ) {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.fittedSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        // Not drawn, but it names the window for VoiceOver and the Window menu.
        window.title = "Set Up \(AppIdentity.displayName)"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // Normal level on purpose: a floating window covers the very switches
        // System Settings is opened for.
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        self.init(window: window)
        self.onClosed = onClosed

        let content = NSHostingView(
            rootView: OnboardingFlow(
                start: start, repair: repair,
                layout: layout,
                onFinished: {
                    OnboardingPolicy.forgetSavedStep()
                    onFinished()
                },
                onMakeRoom: { [weak self] step in self?.makeRoom(for: step) },
                onAccessChange: { [weak self] step in self?.returnOnceGranted(step) },
                attempt: attempt,
                checkShortcut: checkShortcut,
                dictationKeyLive: dictationKeyLive
            )
            .environment(microphoneCheck)
        )
        // The window decides its size; steps that need more height scroll.
        content.sizingOptions = []
        window.contentView = content
        setWidth(JotUI.Onboarding.windowWidth)
        window.setContentSize(Self.fittedSize)
        window.center()
        window.delegate = self
    }

    override func showWindow(_ sender: Any?) {
        if window?.isMiniaturized == true { window?.deminiaturize(sender) }
        super.showWindow(sender)
    }

    /// The designed size, or what a short display has room for.
    private static var fittedSize: NSSize {
        let available = (NSScreen.main?.visibleFrame.height ?? .infinity) - 2 * JotUI.Spacing.l
        return NSSize(
            width: JotUI.Onboarding.windowWidth,
            height: max(JotUI.Onboarding.minWindowHeight, min(JotUI.Onboarding.windowHeight, available))
        )
    }

    /// The width follows the rail; only the height is the user's to change.
    private func setWidth(_ width: CGFloat) {
        window?.contentMinSize = NSSize(width: width, height: JotUI.Onboarding.minWindowHeight)
        window?.contentMaxSize = NSSize(width: width, height: JotUI.Onboarding.maxWindowHeight)
    }

    // MARK: Beside System Settings

    /// System Settings opens near the middle of the screen. Fold the rail and
    /// step to the right edge, so the instructions stay in sight beside it.
    private func makeRoom(for step: OnboardingStep) {
        guard let window, let area = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        // Editing an existing per-app selection is not a new grant. Let
        // the user finish choosing apps without pulling focus back.
        switch step {
        case .accessibility where AccessibilityTrust.grant == .none: awaitingAccess = step
        case .microphone where AVCaptureDevice.authorizationStatus(for: .audio) != .authorized: awaitingAccess = step
        default: awaitingAccess = nil
        }
        let width = JotUI.Onboarding.compactWindowWidth
        layout.showsRail = false
        setWidth(width)
        window.setFrame(NSRect(
            x: max(area.minX, area.maxX - width - JotUI.Spacing.l),
            y: max(area.minY, area.midY - window.frame.height / 2),
            width: width,
            height: window.frame.height
        ), display: true)
    }

    /// Unfold to the left, so nothing in the step moves under the pointer that
    /// may have just clicked it.
    func windowDidBecomeKey(_ notification: Notification) {
        guard !layout.showsRail, let window else { return }
        awaitingAccess = nil
        let width = JotUI.Onboarding.windowWidth
        let area = (window.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
        let right = min(area.maxX, window.frame.maxX)
        layout.showsRail = true
        setWidth(width)
        window.setFrame(NSRect(
            x: max(area.minX, right - width),
            y: window.frame.minY,
            width: width,
            height: window.frame.height
        ), display: true)
    }

    /// An activation request is cooperative. Never cover another app if
    /// macOS declines it or the user already minimized this window.
    private func returnOnceGranted(_ step: OnboardingStep) {
        guard awaitingAccess == step, let window, !window.isMiniaturized else { return }
        awaitingAccess = nil
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// Tearing down `contentView` synchronously triggers `onDisappear` and cancels
    /// every structured `.task`, ensuring the mic-test engine stops on red-button close.
    func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
        onClosed?()
    }
}

extension Notification.Name {
    static let onboardingJumpToScreen = Notification.Name("com.ammaar.jot.onboarding.jump")
}

/// What the window's size and its content have to agree on.
@MainActor
@Observable
private final class SetupWindowLayout {
    var showsRail = true
    var currentStep: OnboardingStep = .welcome
}

// MARK: - Flow

private struct OnboardingFlow: View {
    let layout: SetupWindowLayout
    let onFinished: () -> Void
    let onMakeRoom: (OnboardingStep) -> Void
    let onAccessChange: (OnboardingStep) -> Void
    let attempt: PracticeAttempt
    let dictationKeyLive: () -> Bool

    @Environment(MicrophoneCheck.self) private var microphoneCheck
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var navigation: OnboardingPolicy.Navigation
    @State private var watch: SetupWatch
    private var screen: OnboardingStep { navigation.current }
    @State private var launchAtLogin: Bool?

    init(
        start: OnboardingStep,
        repair: OnboardingStep? = nil,
        layout: SetupWindowLayout,
        onFinished: @escaping () -> Void,
        onMakeRoom: @escaping (OnboardingStep) -> Void,
        onAccessChange: @escaping (OnboardingStep) -> Void,
        attempt: PracticeAttempt,
        checkShortcut: @escaping (OnboardingStep, Bool) -> Bool,
        dictationKeyLive: @escaping () -> Bool
    ) {
        self.layout = layout
        self.onFinished = onFinished
        self.onMakeRoom = onMakeRoom
        self.onAccessChange = onAccessChange
        self.attempt = attempt
        self.dictationKeyLive = dictationKeyLive
        var path = OnboardingPolicy.Navigation(
            start: start, key: SettingsStore().hotkeyKey, conflict: FnUsageAdvisor.globeKeyConflictsWithFn
        )
        if let repair { path.repair(repair) }
        layout.currentStep = path.current
        _watch = State(initialValue: SetupWatch(checkShortcut: checkShortcut))
        _navigation = State(initialValue: path)
    }

    var body: some View {
        HStack(spacing: 0) {
            if layout.showsRail {
                SetupRail(current: screen, furthest: navigation.furthest, onSelect: go)
                    .frame(width: JotUI.Onboarding.railWidth)
            }
            VStack(alignment: .leading, spacing: 0) {
                backBar
                step
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background(JotUI.Colors.windowBackground.ignoresSafeArea())
        .environment(watch)
        .task(id: screen) {
            guard navigation.furthest.index > OnboardingStep.apiKey.index else { return }
            await watch.run(dictationKeyLive: dictationKeyLive, screen: screen)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if navigation.furthest.index > OnboardingStep.apiKey.index {
                watch.refresh(dictationKeyLive: dictationKeyLive, screen: screen)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .onboardingJumpToScreen)) { note in
            if let target = note.object as? OnboardingStep { go(to: target) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .gtSettingDidChange).receive(on: RunLoop.main)) { note in
            switch note.object as? String {
            case "microphone" where AVCaptureDevice.authorizationStatus(for: .audio) == .authorized:
                onAccessChange(.microphone)
            case "accessibility" where AccessibilityTrust.grant != .none:
                onAccessChange(.accessibility)
            default:
                break
            }
        }
    }

    /// Always takes its height, so the headline sits at one place on every step.
    private var backBar: some View {
        HStack {
            if navigation.canGoBack {
                Button(action: goBack) {
                    Label("Back", systemImage: "chevron.left")
                        .jotFont(.body)
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                        .frame(minHeight: JotUI.Onboarding.controlTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableButtonStyle())
                .keyboardShortcut("[", modifiers: .command)
                .help("Back (⌘[)")
            }
        }
        .frame(height: JotUI.Onboarding.controlTarget)
        .padding(.horizontal, JotUI.Onboarding.contentInset)
        .padding(.bottom, JotUI.Spacing.xs)
    }

    private var step: some View {
        ZStack {
            ScrollView {
                currentScreen
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, JotUI.Onboarding.contentInset)
                    .padding(.bottom, JotUI.Spacing.xl)
            }
            .scrollBounceBehavior(.basedOnSize)
            // Per step, so each one starts at its top. The old step leaves at
            // once: two overlapping pages of text are never worth reading.
            .id(screen)
            .transition(.asymmetric(
                insertion: reduceMotion
                    ? .opacity
                    : .offset(y: JotUI.Onboarding.entranceOffset).combined(with: .opacity),
                removal: .identity
            ))
        }
        .animation(reduceMotion ? JotMotion.reducedMotion : JotMotion.stepEntrance, value: screen)
    }

    @ViewBuilder
    private var currentScreen: some View {
        let source = screen
        let advance = { self.advance(from: source) }
        switch screen {
        case .welcome: WelcomeScreen(onNext: advance)
        case .apiKey: ServiceSetupScreen(onNext: advance, isCurrent: { screen == .apiKey })
        case .microphone: MicScreen(onNext: advance, onMakeRoom: { onMakeRoom(source) })
        case .accessibility:
            AccessibilityScreen(onNext: advance, onMakeRoom: { onMakeRoom(source) }, dictationKeyLive: dictationKeyLive)
        case .howTo: HowToScreen(onNext: advance)
        case .globeKey: GlobeKeyScreen(onNext: advance, onMakeRoom: { onMakeRoom(source) })
        case .tryIt:
            TryItScreen(
                onNext: advance, attempt: attempt,
                dictationKeyLive: dictationKeyLive, onRepair: repair
            )
        case .done:
            DoneScreen(onFinish: onFinished, dictationKeyLive: dictationKeyLive, onRepair: repair,
                       launchAtLogin: $launchAtLogin)
        }
    }

    // MARK: Navigation

    private func advance(from source: OnboardingStep) {
        move {
            $0.advance(from: source, key: SettingsStore().hotkeyKey, conflict: FnUsageAdvisor.globeKeyConflictsWithFn)
        }
    }

    private func goBack() { move { $0.back() } }
    private func repair(_ step: OnboardingStep) { move { $0.repair(step) } }

    private func go(to step: OnboardingStep) {
        move {
            $0.jump(to: step, key: SettingsStore().hotkeyKey, conflict: FnUsageAdvisor.globeKeyConflictsWithFn)
        }
    }

    private func move(_ action: (inout OnboardingPolicy.Navigation) -> Void) {
        var next = navigation
        action(&next)
        guard next != navigation else { return }
        if screen == .microphone { microphoneCheck.stop() }
        OnboardingPolicy.saveStep(next.resumeStep)
        layout.currentStep = next.current
        navigation = next
    }
}

// MARK: - Progress rail

private extension OnboardingStep {
    var railTitle: String {
        switch self {
        case .welcome: "Welcome"
        case .apiKey: "Transcription"
        case .microphone: "Microphone"
        case .accessibility: "Typing access"
        case .howTo: "Dictation key"
        case .globeKey: "Globe key"
        case .tryIt: "Try it"
        case .done: "Review"
        }
    }

    var railSymbol: String {
        switch self {
        case .welcome: "hand.wave"
        case .apiKey: "waveform"
        case .microphone: "mic"
        case .accessibility: "text.insert"
        case .howTo: "keyboard"
        case .globeKey: "globe"
        case .tryIt: "text.bubble"
        case .done: "flag.checkered"
        }
    }
}

/// Every step by name, grouped by what it is for. Steps already reached are
/// buttons; the rest show what is still to come.
private struct SetupRail: View {
    let current: OnboardingStep
    let furthest: OnboardingStep
    let onSelect: (OnboardingStep) -> Void
    private let settings = ObservableSettings.shared
    @Environment(SetupWatch.self) private var watch
    /// A Globe key change in System Settings has no notification.
    @State private var activations = 0

    private struct Section {
        let title: String?
        let steps: [OnboardingStep]
    }

    private static let sections = [
        Section(title: nil, steps: [.welcome]),
        Section(title: "Your voice", steps: [.apiKey, .microphone]),
        Section(title: "Your Mac", steps: [.accessibility, .howTo, .globeKey]),
        Section(title: "Dictate", steps: [.tryIt, .done]),
    ]

    var body: some View {
        // Read here so a change to any of them redraws the marks.
        _ = (settings.revision, activations)
        let visible = OnboardingPolicy.visibleSteps(
            current: current,
            hotkeyKey: settings.hotkeyKey,
            globeKeyConflicts: FnUsageAdvisor.globeKeyConflictsWithFn
        )
        return VStack(alignment: .leading, spacing: 0) {
            // Also what keeps the list from scrolling up under the window's
            // close button: a scroll view at the top would extend beneath it.
            Text("Set up \(AppIdentity.displayName)")
                .jotFont(.title)
                .foregroundStyle(JotUI.Colors.onSurface)
                .lineLimit(1)
                .frame(height: JotUI.Onboarding.controlTarget)
                .padding(.horizontal, JotUI.Spacing.l)
                .padding(.bottom, JotUI.Spacing.xs)
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
                    ForEach(Self.sections.indices, id: \.self) { index in
                        section(Self.sections[index], visible: visible)
                    }
                }
                .padding(.horizontal, JotUI.Spacing.s)
                .padding(.bottom, JotUI.Spacing.s)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(JotUI.Colors.surfaceContainer.ignoresSafeArea())
        .overlay(alignment: .trailing) { Divider().ignoresSafeArea() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Setup steps")
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            activations += 1
        }
    }

    private func section(_ section: Section, visible: [OnboardingStep]) -> some View {
        VStack(alignment: .leading, spacing: JotUI.Settings.lineGap) {
            if let title = section.title {
                Text(title)
                    .jotFont(.label)
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                    .padding(.horizontal, JotUI.Spacing.xs)
                    .padding(.bottom, JotUI.Settings.lineGap)
                    .accessibilityAddTraits(.isHeader)
            }
            ForEach(section.steps.filter(visible.contains), id: \.self) { step in
                RailRow(
                    step: step,
                    mark: mark(for: step),
                    position: (visible.firstIndex(of: step) ?? 0) + 1,
                    count: visible.count
                ) { onSelect(step) }
            }
        }
    }

    /// A check means the thing works, not that its page was visited: most
    /// steps can be skipped.
    private func mark(for step: OnboardingStep) -> RailRow.Mark {
        if step == current { return .current }
        guard step.index <= furthest.index else { return .upcoming }
        switch step {
        case .welcome: return .ready
        case .howTo: return watch.snapshot?.keyLive == true ? .ready : .reached
        case .apiKey:
            guard let snapshot = watch.snapshot, !snapshot.serviceChecking else { return .reached }
            guard snapshot.serviceReady else { return .incomplete }
            return snapshot.provider.isOnDevice ? .ready : .keySaved
        case .microphone: return watch.snapshot?.microphone == .authorized ? .ready : .incomplete
        case .accessibility:
            guard let snapshot = watch.snapshot else { return .reached }
            return snapshot.grant == .none ? .incomplete : .ready
        case .globeKey: return FnUsageAdvisor.globeKeyConflictsWithFn ? .reached : .ready
        case .tryIt, .done: return .reached
        }
    }
}

private struct RailRow: View {
    enum Mark { case current, ready, keySaved, incomplete, reached, upcoming }

    let step: OnboardingStep
    let mark: Mark
    let position: Int
    let count: Int
    let action: () -> Void
    var body: some View {
        SidebarButton(title: step.railTitle, symbol: symbol, glyphColor: glyphColor,
                      selected: mark == .current, unavailable: mark == .upcoming, action: action)
            .accessibilityLabel("\(step.railTitle), step \(position) of \(count)")
            .accessibilityValue(status)
    }

    private var symbol: String {
        switch mark {
        case .ready: "checkmark.circle.fill"
        case .keySaved: "key"
        case .incomplete: "exclamationmark.circle"
        case .current, .reached, .upcoming: step.railSymbol
        }
    }

    private var glyphColor: Color {
        switch mark {
        case .current, .incomplete: JotUI.Colors.voice
        case .ready: JotUI.Colors.success
        case .keySaved, .reached, .upcoming: JotUI.Colors.onSurfaceVariant
        }
    }

    private var status: String {
        switch mark {
        case .current: "Current step"
        case .ready: "Ready"
        case .keySaved: "Key saved"
        case .incomplete: "Not set up yet"
        case .reached: ""
        case .upcoming: "Not reached yet"
        }
    }
}

// MARK: - Shared pieces

@MainActor
func setupCaption(_ text: String, isError: Bool = false, alignment: TextAlignment = .leading) -> some View {
    CaptionText(text, isError: isError, alignment: alignment, style: .setupDetail)
}

struct ScreenScaffold<Content: View>: View {
    let headline: String
    let body_: String
    let content: Content
    @AccessibilityFocusState private var headlineFocused: Bool

    init(_ headline: String, _ body: String, @ViewBuilder content: () -> Content) {
        self.headline = headline
        self.body_ = body
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: JotUI.Spacing.l) {
            VStack(alignment: .leading, spacing: JotUI.Spacing.xs) {
                Text(headline)
                    .jotFont(.setupTitle)
                    .foregroundStyle(JotUI.Colors.onSurface)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($headlineFocused)
                Text(body_)
                    .jotFont(.body)
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }
            content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // The button VoiceOver was on left with the last step; start this one
        // at its headline.
        .task { headlineFocused = true }
    }
}

/// The one raised surface in setup. The content brings its own stack.
struct SetupCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: JotUI.Radius.large, style: .continuous)
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(JotUI.Spacing.m)
            .background(shape.fill(JotUI.Colors.surface))
            .overlay(shape.strokeBorder(
                JotUI.Colors.outlineVariant.opacity(JotUI.Onboarding.cardBorderOpacity),
                lineWidth: JotUI.Settings.cardBorder
            ))
    }
}

struct PrimaryButton: View {
    let title: String
    var disabled = false
    /// Return presses it. Off by default: a step with a text field, or one
    /// that dictates, must not be sent on by a Return meant for the text.
    var isDefault = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .jotFont(.title)
                // Disabled keeps legible contrast over its grey container in dark mode.
                .foregroundStyle(disabled ? JotUI.Colors.onSurface.opacity(0.55) : JotUI.Colors.onVoice)
                .padding(.horizontal, JotUI.Spacing.xl)
                .padding(.vertical, JotUI.Spacing.xs)
                .background(Capsule().fill(disabled
                    ? JotUI.Colors.onSurface.opacity(0.14)
                    : JotUI.Colors.voice))
                .contentShape(Capsule())
        }
        .buttonStyle(PressableButtonStyle())
        .keyboardShortcut(isDefault ? .defaultAction : nil)
        .disabled(disabled)
    }
}

struct SecondaryButton: View {
    let title: String
    var style: JotTextStyle = .labelSmall
    var tint: Color = JotUI.Colors.onSurfaceVariant
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .frame(minHeight: JotUI.Onboarding.controlTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .jotFont(style)
        .foregroundStyle(tint)
    }
}

// MARK: - Welcome

private struct WelcomeScreen: View {
    let onNext: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
            if let icon = AboutPane.appIcon {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: JotUI.Onboarding.heroIcon, height: JotUI.Onboarding.heroIcon)
                    .padding(-JotUI.Onboarding.heroIconMargin)
                    .accessibilityHidden(true)
            }
            ScreenScaffold("Speak. It types.", "Hold a key to dictate, then release to type. See how Smart transcription can clean up your words.") {
                VStack(alignment: .leading, spacing: JotUI.Spacing.l) {
                    DictationDemo()
                    PrimaryButton(title: "Get started", isDefault: true, action: onNext)
                }
            }
        }
    }
}

/// What was said beside what gets typed. It plays through its examples once
/// and then rests; any of them can be picked, stopped or played again.
private struct DictationDemo: View {
    private struct Example {
        let title: String
        let heard: String
        let written: String
    }

    private enum Playback { case tour, single, resting }

    private struct Run: Equatable {
        let example: Int
        let playback: Playback
        let still: Bool
    }

    private static let examples = [
        Example(title: "Change of mind",
                heard: "um so let’s meet at 1pm… actually no, 2pm",
                written: "Let’s meet at 2pm."),
        Example(title: "Filler words",
                heard: "can you uh send me the, um, final numbers by friday",
                written: "Can you send me the final numbers by Friday?"),
        Example(title: "New paragraph",
                heard: "hey Sam, new paragraph, the uh draft is ready for you",
                written: "Hey Sam,\n\nThe draft is ready for you."),
    ]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityPlayAnimatedImages) private var playAnimatedImages
    @State private var selected = 0
    @State private var playback = Playback.tour
    @State private var heardWords = 0
    @State private var writtenCharacters = 0

    private var still: Bool { reduceMotion || !playAnimatedImages }
    private var animating: Bool { playback != .resting && !still }
    private var example: Example { Self.examples[selected] }
    private var speaking: Bool { animating && heardWords < Self.words(example.heard).count }

    var body: some View {
        SetupCard {
            VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
                HStack(spacing: JotUI.Spacing.xs) {
                    Picker("Example", selection: Binding(
                        get: { selected },
                        set: { play($0, as: .single) }
                    )) {
                        ForEach(Self.examples.indices, id: \.self) { index in
                            Text(Self.examples[index].title).tag(index)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    if !still { playButton }
                }
                VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
                    line("You say", heardText, ink: JotUI.Colors.onSurfaceVariant, sizedFor: \.heard) {
                        VoiceBars(beat: speaking ? heardWords : nil)
                    }
                    Divider()
                    line("\(AppIdentity.displayName) types", writtenText, ink: JotUI.Colors.onSurface, sizedFor: \.written) {
                        Image(systemName: "character.cursor.ibeam")
                            .font(.system(size: JotUI.Onboarding.demoGlyph, weight: .medium))
                            .foregroundStyle(JotUI.Colors.voice)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    "You say: \(example.heard). \(AppIdentity.displayName) types: \(example.written)"
                )
            }
        }
        .task(id: Run(example: selected, playback: playback, still: still)) {
            // The only error is cancellation: another example, or a new step.
            try? await perform()
        }
    }

    private var playButton: some View {
        Button {
            if playback == .resting { play(0, as: .tour) } else { playback = .resting }
        } label: {
            Image(systemName: playback == .resting ? "play.fill" : "pause.fill")
                .frame(width: JotUI.Onboarding.controlTarget, height: JotUI.Onboarding.controlTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(playback == .resting ? "Play examples" : "Stop examples")
        .help(playback == .resting ? "Play the examples" : "Stop the animation")
    }

    private func line(
        _ label: String,
        _ text: AttributedString,
        ink: Color,
        sizedFor text_: KeyPath<Example, String>,
        @ViewBuilder glyph: () -> some View
    ) -> some View {
        HStack(alignment: .top, spacing: JotUI.Spacing.s) {
            glyph()
                .frame(width: VoiceBars.width, height: JotUI.Onboarding.voiceBarHeight)
            VStack(alignment: .leading, spacing: JotUI.Spacing.xxs) {
                Text(label)
                    .jotFont(.label)
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                ZStack(alignment: .topLeading) {
                    // Room for the longest example, so nothing below moves.
                    ForEach(Self.examples.indices, id: \.self) { index in
                        Text(Self.examples[index][keyPath: text_]).hidden()
                    }
                    Text(text).foregroundStyle(ink)
                }
                .jotFont(.bodyLarge)
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Text so far

    private var heardText: AttributedString {
        guard animating else { return AttributedString(example.heard) }
        let spoken = Self.words(example.heard).prefix(heardWords).joined(separator: " ")
        return Self.revealed(example.heard, characters: spoken.count)
    }

    private var writtenText: AttributedString {
        guard animating else { return AttributedString(example.written) }
        return Self.revealed(example.written, characters: writtenCharacters)
    }

    private static func words(_ text: String) -> [Substring] { text.split(separator: " ") }

    /// The rest is laid out but clear, so a line never rewraps as it fills.
    private static func revealed(_ text: String, characters: Int) -> AttributedString {
        let shown = AttributedString(String(text.prefix(characters)))
        var rest = AttributedString(String(text.dropFirst(characters)))
        rest.swiftUI.foregroundColor = .clear
        return shown + rest
    }

    // MARK: Playing

    private func play(_ index: Int, as playback: Playback) {
        heardWords = 0
        writtenCharacters = 0
        selected = index
        self.playback = playback
    }

    private func perform() async throws {
        guard animating else { return }
        heardWords = 0
        writtenCharacters = 0
        for count in 1...Self.words(example.heard).count {
            heardWords = count
            try await Task.sleep(for: JotMotion.Demo.word)
        }
        try await Task.sleep(for: JotMotion.Demo.thinking)
        for count in 1...example.written.count {
            writtenCharacters = count
            try await Task.sleep(for: JotMotion.Demo.character)
        }
        guard playback == .tour, selected + 1 < Self.examples.count else {
            playback = .resting
            return
        }
        try await Task.sleep(for: JotMotion.Demo.reading)
        play(selected + 1, as: .tour)
    }
}

/// The icon's five bars: its own silhouette at rest, moving with each word.
private struct VoiceBars: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Which word is being spoken; nil when nobody is speaking.
    let beat: Int?

    private static let silhouette: [CGFloat] = [0.36, 0.69, 1, 0.69, 0.36]
    static let width = JotUI.Onboarding.voiceBarWidth * CGFloat(silhouette.count)
        + JotUI.Onboarding.voiceBarGap * CGFloat(silhouette.count - 1)

    var body: some View {
        HStack(spacing: JotUI.Onboarding.voiceBarGap) {
            ForEach(Self.silhouette.indices, id: \.self) { index in
                Capsule()
                    .fill(LinearGradient(colors: JotUI.Colors.voiceGlow, startPoint: .top, endPoint: .bottom))
                    .frame(
                        width: JotUI.Onboarding.voiceBarWidth,
                        height: JotUI.Onboarding.voiceBarHeight * height(at: index)
                    )
            }
        }
        .animation(reduceMotion ? nil : JotMotion.defaultSpatial, value: beat)
    }

    /// Repeatable, uneven movement: each bar swings to its own rhythm.
    private func height(at index: Int) -> CGFloat {
        guard let beat else { return Self.silhouette[index] }
        let swing = abs(sin(Double(beat) * 1.7 + Double(index) * 2.1))
        return max(Self.silhouette[0] / 2, Self.silhouette[index] * CGFloat(0.4 + 0.6 * swing))
    }
}
