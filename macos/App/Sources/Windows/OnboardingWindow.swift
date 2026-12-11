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
import ApplicationServices
import AVFoundation
import ServiceManagement
import SwiftUI
import JotCore

/// First-launch onboarding: welcome → key → mic → accessibility → Globe key →
/// try it → done. Warm, plain-spoken, one screen at a time (experience spec §5).
@MainActor
final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    private var onClosed: (() -> Void)?

    convenience init(
        resuming: Bool = true,
        onFinished: @escaping () -> Void,
        onClosed: @escaping () -> Void,
        latestRecord: @escaping () -> DictationRecord? = { nil }
    ) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = ""
        window.titlebarAppearsTransparent = true
        // Pin the SwiftUI content to the design size — assigning an NSHostingView
        // whose fitting size is unbounded (Spacer + maxHeight: .infinity) resizes
        // the window to near screen height.
        window.contentView = NSHostingView(
            rootView: OnboardingFlow(
                start: resuming ? OnboardingFlow.savedScreen : .welcome,
                onFinished: {
                    OnboardingFlow.forgetSavedScreen()
                    onFinished()
                },
                latestRecord: latestRecord
            )
                .frame(width: 640, height: 560)
        )
        window.setContentSize(NSSize(width: 640, height: 560))
        window.center()
        // Setup sends people into System Settings twice (microphone, then
        // accessibility), and every trip steals focus. Jot is an accessory app,
        // so it has no Dock icon and no Cmd-Tab entry — once this window fell
        // behind System Settings there was NO way back to it except finding the
        // menu bar icon, and users reported exactly that. Floating keeps it in
        // sight the whole time, which also means they watch the checkmark flip.
        window.level = .floating
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        self.init(window: window)
        self.onClosed = onClosed
        window.delegate = self
        makeRoomObserver = NotificationCenter.default.addObserver(
            forName: .onboardingMakeRoom, object: nil, queue: .main
        ) { [weak window] _ in
            MainActor.assumeIsolated { Self.moveAside(window) }
        }
    }

    private var makeRoomObserver: NSObjectProtocol?

    /// System Settings opens in the middle of the screen, which is where this
    /// floating window sits: it covered the very list the user was sent to.
    /// It steps to the right edge instead, still in sight.
    private static func moveAside(_ window: NSWindow?) {
        guard let window, let area = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        let origin = NSPoint(
            x: area.maxX - window.frame.width - JotUI.Spacing.l,
            y: area.midY - window.frame.height / 2
        )
        window.setFrameOrigin(origin)
    }

    /// Red-button close mid-flow must stop any live resources — the mic-test
    /// engine kept the mic (and the orange dot) alive forever (audit #6).
    func windowWillClose(_ notification: Notification) {
        if let makeRoomObserver { NotificationCenter.default.removeObserver(makeRoomObserver) }
        makeRoomObserver = nil
        NotificationCenter.default.post(name: .onboardingWindowClosed, object: nil)
        onClosed?()
    }
}

extension Notification.Name {
    static let onboardingWindowClosed = Notification.Name("com.ammaar.jot.onboarding.closed")
    static let onboardingJumpToScreen = Notification.Name("com.ammaar.jot.onboarding.jump")
    /// A screen is about to open System Settings.
    static let onboardingMakeRoom = Notification.Name("com.ammaar.jot.onboarding.make-room")
}

private struct OnboardingFlow: View {
    let onFinished: () -> Void
    var latestRecord: () -> DictationRecord? = { nil }

    enum Screen: Int, CaseIterable {
        case welcome, apiKey, microphone, accessibility, globeKey, howTo, tryIt, done
    }

    private static let savedScreenKey = "onboarding.screen"

    /// The step setup was closed on, so reopening it carries on from there
    /// instead of walking the user past screens they already dealt with.
    static var savedScreen: Screen {
        Screen(rawValue: UserDefaults.standard.integer(forKey: savedScreenKey)) ?? .welcome
    }

    static func forgetSavedScreen() {
        UserDefaults.standard.removeObject(forKey: savedScreenKey)
    }

    init(start: Screen, onFinished: @escaping () -> Void, latestRecord: @escaping () -> DictationRecord?) {
        self.onFinished = onFinished
        self.latestRecord = latestRecord
        _screen = State(initialValue: start)
    }

    @State private var screen: Screen
    /// Where we came from, so Back honours screens that were skipped (the Globe
    /// step) instead of guessing with rawValue - 1. Reported from the wild:
    /// "I accidentally skipped past the key screen and I can't get back."
    @State private var backStack: [Screen] = []
    /// Which way the screens slide. Back used to slide the same way as
    /// Continue, so going back looked like going on to another new screen.
    @State private var forward = true
    @Environment(\.colorScheme) private var scheme
    private var grad: CGFloat { scheme.typeGrade }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: JotUI.Spacing.l)
            currentScreen
                .frame(maxWidth: 480)
                .transition(.asymmetric(
                    insertion: .move(edge: forward ? .trailing : .leading).combined(with: .opacity),
                    removal: .move(edge: forward ? .leading : .trailing).combined(with: .opacity)
                ))
                .id(screen)
            Spacer()
            progressDots
                .padding(.bottom, JotUI.Spacing.l)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(JotUI.Colors.windowBackground)
        .overlay(alignment: .topLeading) {
            if !backStack.isEmpty {
                Button(action: goBack) {
                    Label("Back", systemImage: "chevron.left")
                        .font(JotUI.TypeScale.body(grad: grad))
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                        .padding(.horizontal, JotUI.Spacing.s)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut("[", modifiers: .command)
                .padding(.leading, JotUI.Spacing.s)
                .padding(.top, JotUI.Spacing.s)
                .transition(.opacity)
            }
        }
        .animation(JotMotion.expressiveDefaultSpatial, value: screen)
        .onChange(of: screen) { _, shown in
            UserDefaults.standard.set(shown.rawValue, forKey: Self.savedScreenKey)
        }
        // jot://onboarding/<n> — deep-link to a screen (automation + UI checks).
        .onReceive(NotificationCenter.default.publisher(for: .onboardingJumpToScreen)) { note in
            if let index = note.object as? Int, let target = Screen(rawValue: index) {
                backStack.append(screen)
                show(target, forward: true)
            }
        }
    }

    @ViewBuilder
    private var currentScreen: some View {
        switch screen {
        case .welcome: WelcomeScreen(onNext: { advance() })
        case .apiKey: ServiceSetupScreen(onNext: { advance() })
        case .microphone: MicScreen(onNext: { advance() })
        case .accessibility: AccessibilityScreen(onNext: { advance() }, onLater: onFinished)
        case .globeKey: GlobeKeyScreen(onNext: { advance() })
        case .howTo: HowToScreen(onNext: { advance() })
        case .tryIt: TryItScreen(onNext: { advance() }, latestRecord: latestRecord)
        case .done: DoneScreen(onFinish: onFinished)
        }
    }

    private func advance() {
        var next = Screen(rawValue: screen.rawValue + 1) ?? .done
        // The Globe screen is only for someone dictating with fn whose Mac
        // still uses that key for something else. It used to show for any
        // dictation key, and asked for a system change that key did not need.
        if next == .globeKey,
           SettingsStore().hotkeyKey != .fn || !FnUsageAdvisor.currentGlobeKeyAction().conflictsWithFnHotkey {
            next = .howTo
        }
        backStack.append(screen)
        show(next, forward: true)
    }

    private func goBack() {
        guard let previous = backStack.popLast() else { return }
        show(previous, forward: false)
    }

    /// A leaving screen keeps the transition it was last rendered with, so a
    /// change of direction has to reach it BEFORE it leaves: flip `forward`,
    /// let that render, then switch screens on the next main-actor turn.
    private func show(_ target: Screen, forward: Bool) {
        guard forward != self.forward else {
            screen = target
            return
        }
        self.forward = forward
        Task { @MainActor in screen = target }
    }

    private var progressDots: some View {
        HStack(spacing: JotUI.Spacing.xs) {
            ForEach(Screen.allCases, id: \.rawValue) { s in
                // The current step stretches into a pill — where you are reads
                // at a glance, and the stretch travels with you.
                Capsule()
                    .fill(s == screen ? JotUI.Colors.primary : JotUI.Colors.outlineVariant)
                    .frame(
                        width: s == screen ? JotUI.Onboarding.activeDotWidth : JotUI.Onboarding.dotSize,
                        height: JotUI.Onboarding.dotSize
                    )
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(screen.rawValue + 1) of \(Screen.allCases.count)")
    }
}

// MARK: - Shared pieces

private struct ScreenScaffold<Content: View>: View {
    let headline: String
    let body_: String
    let content: Content
    @Environment(\.colorScheme) private var scheme

    init(_ headline: String, _ body: String, @ViewBuilder content: () -> Content) {
        self.headline = headline
        self.body_ = body
        self.content = content()
    }

    var body: some View {
        VStack(spacing: JotUI.Spacing.l) {
            Text(headline)
                .font(JotUI.TypeScale.display(grad: scheme.typeGrade))
                .foregroundStyle(JotUI.Colors.onSurface)
                .multilineTextAlignment(.center)
            Text(body_)
                .font(JotUI.TypeScale.body(grad: scheme.typeGrade))
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            content
        }
    }
}

private struct PrimaryButton: View {
    @Environment(\.colorScheme) private var scheme
    private var grad: CGFloat { scheme.typeGrade }
    let title: String
    var disabled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(JotUI.TypeScale.title(grad: grad))
                // Disabled needs its OWN pair. Keeping onPrimary (a dark navy in
                // dark mode) over a grey container put dark text on a dark pill:
                // 1.37:1, effectively invisible — reported from the wild.
                // Material's 38% disabled label would only reach 2.8:1, and this
                // particular button is what a first-time user stares at while
                // they go and fetch their API key, so it is legible on purpose:
                // 4.2:1 dark / 3.4:1 light, still obviously inactive.
                .foregroundStyle(disabled ? JotUI.Colors.onSurface.opacity(0.55) : JotUI.Colors.onPrimary)
                .padding(.horizontal, JotUI.Spacing.xl)
                .padding(.vertical, JotUI.Spacing.s)
                .background(Capsule().fill(disabled
                    ? JotUI.Colors.onSurface.opacity(0.14)
                    : JotUI.Colors.primary))
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(disabled)
    }
}

/// Press feedback for the onboarding CTA: a squeeze on `.fastSpatial` instead
/// of `.plain`'s dim, which on the primary fill read as "disabled".
private struct PressableButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && isEnabled
        configuration.label
            .scaleEffect(pressed && !reduceMotion ? JotMotion.Press.scale : 1)
            .opacity(pressed && reduceMotion ? 0.8 : 1)
            .animation(reduceMotion ? JotMotion.reducedMotion : JotMotion.fastSpatial, value: pressed)
    }
}

private struct PermissionCard: View {
    @Environment(\.colorScheme) private var scheme
    private var grad: CGFloat { scheme.typeGrade }
    let icon: String
    let title: String
    let granted: Bool
    var actionTitle = "Grant"
    let action: () -> Void

    var body: some View {
        HStack(spacing: JotUI.Spacing.s) {
            Image(systemName: icon)
                .font(.system(size: 18))
                .foregroundStyle(granted ? JotUI.Colors.success : JotUI.Colors.primary)
                .frame(width: 28)
            Text(title)
                .font(JotUI.TypeScale.body(grad: grad))
                .foregroundStyle(JotUI.Colors.onSurface)
            Spacer()
            if granted {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(JotUI.Colors.success)
                    .transition(.scale.combined(with: .opacity))
            } else {
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
            }
        }
        .padding(JotUI.Spacing.m)
        .background(RoundedRectangle(cornerRadius: JotUI.Radius.large).fill(JotUI.Colors.surface))
        .overlay(RoundedRectangle(cornerRadius: JotUI.Radius.large).strokeBorder(JotUI.Colors.outlineVariant.opacity(0.3), lineWidth: 1))
        .animation(JotMotion.expressiveFastSpatial, value: granted)
    }
}

// MARK: - Screens

private struct WelcomeScreen: View {
    @Environment(\.colorScheme) private var scheme
    private var grad: CGFloat { scheme.typeGrade }
    let onNext: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var demoLevel: Float = 0
    @State private var heardShown = ""
    @State private var cleanShown = ""
    @State private var demoTask: Task<Void, Never>?

    // The whole promise in one loop: messy thought in, clean sentence out.
    private static let heardLine = "um so let's meet at 1pm… actually no, 2pm"
    private static let cleanLine = "Let's meet at 2pm."

    var body: some View {
        ScreenScaffold("Speak. It types.", "Hold a key, say the thing, and polished text lands wherever your cursor is.") {
            VStack(spacing: JotUI.Spacing.m) {
                // The same glass as the real pill, so the demo IS the product.
                WaveformView(level: demoLevel, processing: false)
                    .frame(width: 200, height: JotUI.Pill.height)
                    .gtGlassCapsule()
                demoText
                    .frame(width: 420, height: 48)
                PrimaryButton(title: "Get started", action: onNext)
            }
        }
        .onAppear(perform: startDemo)
        .onDisappear {
            demoTask?.cancel() // process-lifetime leak otherwise (audit L32)
            demoTask = nil
        }
    }

    @ViewBuilder
    private var demoText: some View {
        if reduceMotion {
            VStack(spacing: 2) {
                Text("“\(Self.heardLine)”")
                    .font(JotUI.TypeScale.labelSmall(grad: grad))
                    .italic()
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                Text(Self.cleanLine)
                    .font(JotUI.TypeScale.body(grad: grad))
                    .foregroundStyle(JotUI.Colors.onSurface)
            }
        } else {
            VStack(spacing: 2) {
                Text(heardShown.isEmpty ? " " : "“\(heardShown)”")
                    .font(JotUI.TypeScale.labelSmall(grad: grad))
                    .italic()
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant.opacity(cleanShown.isEmpty ? 1 : 0.45))
                Text(cleanShown.isEmpty ? " " : cleanShown)
                    .font(JotUI.TypeScale.body(grad: grad))
                    .foregroundStyle(JotUI.Colors.onSurface)
            }
            // The typewriter IS the animation — inherited implicit animations
            // crossfade every character and ghost the previous loop's text.
            .transaction { $0.animation = nil }
        }
    }

    private func startDemo() {
        guard !reduceMotion, demoTask == nil else { return }
        demoTask = Task { @MainActor in
            while !Task.isCancelled {
                heardShown = ""; cleanShown = ""
                // "Hearing": the messy line types in while the waveform speaks.
                for char in Self.heardLine {
                    guard !Task.isCancelled else { return }
                    heardShown.append(char)
                    demoLevel = Float.random(in: 0.35...0.8)
                    try? await Task.sleep(nanoseconds: 38_000_000)
                }
                demoLevel = 0.08
                try? await Task.sleep(nanoseconds: 450_000_000)
                // "Writing": the clean line lands, correction already applied.
                for char in Self.cleanLine {
                    guard !Task.isCancelled else { return }
                    cleanShown.append(char)
                    try? await Task.sleep(nanoseconds: 30_000_000)
                }
                try? await Task.sleep(nanoseconds: 2_400_000_000)
            }
        }
    }
}

/// Step 2: pick how dictation is transcribed — a cloud service with the user's
/// own key, or Parakeet on this Mac — and set it up. Every path can be put off
/// ("I'll add it later"): mic and Accessibility setup must never wait on a key.
private struct ServiceSetupScreen: View {
    @Environment(\.colorScheme) private var scheme
    private var grad: CGFloat { scheme.typeGrade }
    typealias Provider = SettingsStore.TranscriptionProvider
    let onNext: () -> Void

    @State private var provider = SettingsStore().transcriptionProvider
    @State private var key = ""
    @State private var resource = SettingsStore().microsoftResource
    @State private var validating = false
    @State private var failed = false
    @State private var saveFailed = false
    /// The server actively rejected the key; its words, when it gave any.
    @State private var rejection: String?
    /// The check could not be performed. We let them past, but we say so.
    @State private var unverified = false
    /// A Gemini key that authenticates but reaches no transcription model —
    /// said here rather than on the first dictation.
    @State private var noModelAccess = false
    /// Replacing a stored key — a user who saved a bad key once had to
    /// UNINSTALL the app to get another chance at this screen.
    @State private var replacing = false
    @State private var stored = false

    @State private var variant = SettingsStore().parakeetVariant
    /// Held by the app, not this screen: "Continue while it downloads" then
    /// Back used to offer the same download again, and Settings could not see it.
    private let downloads = ModelDownloads.shared
    private var downloadProgress: Double? {
        downloads.isRunning(.parakeet) ? downloads.progress(.parakeet) ?? 0 : nil
    }
    private var downloadFailed: Bool { downloads.failure(.parakeet) != nil }
    /// The first load compiles the model for the Neural Engine — minutes, once.
    @State private var preparing = false

    private var showingField: Bool { !stored || replacing }
    private var cleanedKey: String { APIKeyText.clean(key) }
    private var resourceProblem: String? {
        provider == .microsoft ? Microsoft.resourceNameProblem(resource) : nil
    }

    var body: some View {
        ScreenScaffold(
            "Choose how you transcribe.",
            "Your own key with a cloud service — or a model that runs entirely on this Mac."
        ) {
            VStack(spacing: JotUI.Spacing.s) {
                serviceGrid
                Group {
                    if provider == .parakeet {
                        parakeetSetup
                    } else if provider.isOnDevice {
                        onDeviceSetup
                    } else {
                        keySetup
                    }
                }
                .frame(maxWidth: 360)
            }
        }
        .onAppear {
            refreshStored()
            Task { preparing = await ParakeetModel.isPreparing() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .parakeetReadinessDidChange).receive(on: RunLoop.main)) { note in
            preparing = note.object as? ParakeetModel.Readiness == .preparing
        }
        .onChange(of: provider) { _, _ in
            key = ""
            failed = false
            saveFailed = false
            rejection = nil
            unverified = false
            noModelAccess = false
            replacing = false
            refreshStored()
        }
        // The download ending is what makes the model "on this Mac".
        .onChange(of: downloadProgress == nil) { _, _ in refreshStored() }
    }

    // MARK: Choice

    private var serviceGrid: some View {
        LazyVGrid(
            columns: [GridItem(.flexible(), spacing: JotUI.Spacing.xs), GridItem(.flexible(), spacing: JotUI.Spacing.xs)],
            spacing: JotUI.Spacing.xs
        ) {
            ForEach(Provider.offered, id: \.self) { option in
                ServiceChoice(provider: option, selected: option == provider) {
                    guard !validating, downloadProgress == nil else { return }
                    withAnimation(JotMotion.fastEffects) { provider = option }
                }
            }
        }
    }

    // MARK: On-device, with nothing to enter here

    /// Apple Speech and the GGUF models are set up in Settings →
    /// Transcription: one asks macOS for a language, the other needs a model
    /// chosen and downloaded. Neither takes a key, so the key form would be a
    /// dead end — this screen used to show it, and Continue did nothing
    /// because it is guarded on having a Keychain account. Neither is worth a
    /// second copy of the Settings UI here: the menu bar keeps nudging toward
    /// Transcription until the service is ready, exactly as it does for a
    /// cloud key nobody has entered yet.
    @ViewBuilder
    private var onDeviceSetup: some View {
        VStack(spacing: JotUI.Spacing.xs) {
            Label("Runs on this Mac — no key to enter", systemImage: "checkmark.circle.fill")
                .font(JotUI.TypeScale.body(grad: grad))
                .foregroundStyle(JotUI.Colors.success)
            Text(provider == .appleSpeech
                 ? "macOS supplies the model. If your language isn't on this Mac yet, Settings → Transcription asks macOS for it."
                 : "Choose which model to use, and download it, in Settings → Transcription.")
                .font(JotUI.TypeScale.labelSmall(grad: grad))
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            PrimaryButton(title: "Continue") {
                choose()
                onNext()
            }
        }
    }

    // MARK: Cloud key

    @ViewBuilder
    private var keySetup: some View {
        VStack(spacing: JotUI.Spacing.xs) {
            if !showingField {
                Label("\(provider.displayName) key already in your Keychain", systemImage: "checkmark.circle.fill")
                    .font(JotUI.TypeScale.body(grad: grad))
                    .foregroundStyle(JotUI.Colors.success)
                Button("Use a different key") {
                    replacing = true
                    key = ""
                    rejection = nil
                    unverified = false
                    noModelAccess = false
                }
                .buttonStyle(.plain)
                .font(JotUI.TypeScale.labelSmall(grad: grad))
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
            } else {
                if provider == .microsoft {
                    TextField("Azure resource name", text: $resource)
                        .textFieldStyle(.roundedBorder)
                        .font(JotUI.TypeScale.code)
                    if !resource.isEmpty, let resourceProblem {
                        note(resourceProblem, isError: true)
                    }
                }
                SecureField("Paste your \(provider.displayName) API key", text: $key)
                    .textFieldStyle(.roundedBorder)
                    .font(JotUI.TypeScale.code)
                    .onSubmit { if canSave { save() } }
                // Said about what is in the field, not by the service: it never left the Mac.
                if failed, let problem = APIKeyText.problem(cleanedKey) {
                    note(problem, isError: true)
                } else if failed {
                    note(rejection.map { "That key was rejected: \($0)" } ?? "That key didn't work — check it and try again.", isError: true)
                }
                if saveFailed {
                    note("Couldn't save to your Mac's Keychain — try again.", isError: true)
                }
                if let page = provider.keyPage {
                    Link("Get a \(provider.displayName) key", destination: page)
                        .font(JotUI.TypeScale.labelSmall(grad: grad))
                }
            }
            // Outside the field branch: both are about a key that was just
            // SAVED, and saving hides the field.
            if unverified {
                note("Couldn't reach \(provider.displayName) to check this key — saved it anyway. Your first dictation will tell you for sure.", isError: false)
            }
            if noModelAccess {
                note("That key works, but it can't reach Gemini's transcription model yet. You can finish setup — ask for access, then try a dictation.", isError: true)
            }
            if provider != .gemini, showingField {
                note("Optional tone matching uses a Gemini key — add one later in Settings.", isError: false)
            }
            if validating {
                ProgressView().controlSize(.small)
            } else {
                PrimaryButton(title: showingField ? "Save & continue" : "Continue", disabled: showingField && !canSave) {
                    if showingField {
                        save()
                    } else {
                        choose()
                        onNext()
                    }
                }
                if showingField { laterButton }
            }
        }
    }

    private var canSave: Bool { !cleanedKey.isEmpty && resourceProblem == nil }

    private func save() {
        // A fast double-click can land two taps before the spinner draws.
        guard !validating, let account = provider.keychainAccount else { return }
        let candidate = cleanedKey
        let chosen = provider
        validating = true
        failed = false
        saveFailed = false
        rejection = nil
        unverified = false
        noModelAccess = false
        guard APIKeyText.problem(candidate) == nil else {
            failed = true
            validating = false
            return
        }
        let azureResource = resource
        Task {
            let check = await ProviderServices.validate(chosen, key: candidate, microsoftResource: azureResource)
            if case .rejected(let detail) = check {
                rejection = detail
                failed = true
                validating = false
                return
            }
            if chosen == .gemini, check == .valid {
                // "Your key works" must mean dictation works: check the model
                // Gemini transcription ships on — report, never substitute.
                let config = SettingsStore().geminiConfig
                noModelAccess = await GeminiClient(apiKey: { candidate }).resolveAvailableModel(
                    from: [config.transcribeModel], endpoint: config.endpoint
                ) == nil
            }
            unverified = (check == .unreachable)
            guard KeychainStore.saveAPIKey(candidate, account: account) else {
                saveFailed = true
                validating = false
                return
            }
            // With the key, not before it: a resource typed beside a key the
            // service then refused used to be saved anyway.
            if chosen == .microsoft { SettingsStore().setMicrosoftResource(azureResource) }
            choose()
            stored = true
            replacing = false
            validating = false
            // Both need reading, not a timed glimpse: stay, and let Continue
            // be the user's own call.
            if noModelAccess || unverified { return }
            onNext()
        }
    }

    // MARK: On this Mac

    @ViewBuilder
    private var parakeetSetup: some View {
        VStack(spacing: JotUI.Spacing.xs) {
            Picker("Model", selection: $variant) {
                ForEach(ParakeetVariant.allCases, id: \.self) { option in
                    Text(option.displayName).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(downloadProgress != nil)
            .onChange(of: variant) { _, chosen in
                SettingsStore().setParakeetVariant(chosen)
                downloads.clearFailure(.parakeet)
                refreshStored()
            }
            Text("\(variant.summary) · \(variant.downloadSize)")
                .font(JotUI.TypeScale.labelSmall(grad: grad))
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)

            if let downloadProgress {
                ProgressView(value: downloadProgress)
                Text("Downloading from Hugging Face — \(downloadProgress.formatted(.percent.precision(.fractionLength(0))))")
                    .font(JotUI.TypeScale.labelSmall(grad: grad))
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                    .monospacedDigit()
                // The download carries on without this screen; setup need not wait.
                Button("Continue while it downloads") {
                    choose()
                    onNext()
                }
                .buttonStyle(.plain)
                .font(JotUI.TypeScale.labelSmall(grad: grad))
                .foregroundStyle(JotUI.Colors.primary)
            } else if stored {
                Label("\(variant.displayName) is on this Mac", systemImage: "checkmark.circle.fill")
                    .font(JotUI.TypeScale.body(grad: grad))
                    .foregroundStyle(JotUI.Colors.success)
                if preparing {
                    HStack(spacing: JotUI.Spacing.xs) {
                        ProgressView().controlSize(.small)
                        note("Getting it ready for the Neural Engine — one time only, a minute or two. You can carry on.", isError: false)
                    }
                }
                PrimaryButton(title: "Continue") {
                    choose()
                    onNext()
                }
            } else {
                if downloadFailed {
                    note("The download didn't finish — check your connection and try again.", isError: true)
                }
                PrimaryButton(title: "Download \(variant.displayName)") { download() }
                laterButton
            }
        }
    }

    private func download() {
        let chosen = variant
        choose()
        downloads.start(.parakeet) { try await ParakeetModel.download(chosen, progress: $0) }
    }

    // MARK: Shared

    /// The choice is committed when it is set up (or deliberately continued
    /// with), not on every tap in the grid.
    private func choose() {
        let settings = SettingsStore()
        guard settings.transcriptionProvider != provider else { return }
        settings.setTranscriptionProvider(provider)
    }

    private func refreshStored() {
        if provider == .parakeet {
            stored = ParakeetModel.isInstalled(variant)
        } else {
            stored = provider.keychainAccount.map { KeychainStore.hasKey($0) } ?? false
        }
    }

    private var laterButton: some View {
        // Don't wall off mic/Accessibility setup behind this step — the menu
        // bar nudges toward Settings → Transcription until it is done.
        Button("I'll add it later", action: onNext)
            .buttonStyle(.plain)
            .font(JotUI.TypeScale.labelSmall(grad: grad))
            .foregroundStyle(JotUI.Colors.onSurfaceVariant)
    }

    private func note(_ text: String, isError: Bool) -> some View {
        Text(text)
            .font(JotUI.TypeScale.labelSmall(grad: grad))
            .foregroundStyle(isError ? JotUI.Colors.error : JotUI.Colors.onSurfaceVariant)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// One service in the onboarding grid: tile, name, and where it runs.
private struct ServiceChoice: View {
    @Environment(\.colorScheme) private var scheme
    private var grad: CGFloat { scheme.typeGrade }
    let provider: SettingsStore.TranscriptionProvider
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: JotUI.Spacing.xs) {
                IconTile(symbol: provider.symbol, color: provider.tint)
                Text(provider.displayName)
                    .font(JotUI.TypeScale.body(grad: grad))
                    .foregroundStyle(JotUI.Colors.onSurface)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if provider.isOnDevice {
                    Text("On this Mac")
                        .font(JotUI.TypeScale.labelSmall(grad: grad))
                        .foregroundStyle(JotUI.Colors.success)
                }
            }
            .padding(.horizontal, JotUI.Spacing.s)
            .padding(.vertical, JotUI.Onboarding.choiceVerticalPadding)
            .contentShape(RoundedRectangle(cornerRadius: JotUI.Radius.medium, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: JotUI.Radius.medium, style: .continuous)
                    .fill(selected ? JotUI.Colors.primaryContainer.opacity(JotUI.Settings.selectedCardTint)
                          : hovering ? Color.primary.opacity(JotUI.StateLayer.hover)
                          : JotUI.Colors.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: JotUI.Radius.medium, style: .continuous)
                    .strokeBorder(
                        selected ? JotUI.Colors.primary : JotUI.Colors.outlineVariant,
                        lineWidth: selected ? JotUI.Settings.selectedCardBorder : JotUI.Settings.cardBorder
                    )
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(JotMotion.fastEffects, value: hovering)
        .accessibilityLabel("\(provider.displayName), \(provider.isOnDevice ? "on this Mac" : "cloud")")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

private struct MicScreen: View {
    @Environment(\.colorScheme) private var scheme
    private var grad: CGFloat { scheme.typeGrade }
    let onNext: () -> Void
    @State private var granted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    @State private var level: Float = 0
    @State private var meter: AudioCaptureEngine?
    @State private var heard = false
    @State private var advancing = false
    @State private var speechFrames = 0
    /// Users reported setup picking the wrong input with no way to change it —
    /// the menu bar has had a Microphone submenu all along, but onboarding, the
    /// one place you are actually watching a level meter, did not.
    @State private var inputs: [AudioInputDevices.Device] = []
    @State private var selectedInput: AudioDeviceID?
    /// Counts level callbacks, NOT their value. A live mic in a silent room still
    /// ticks (with level ~0); a device that delivers nothing never ticks at all,
    /// which is the only way to tell "quiet" from "dead" from up here.
    @State private var meterTicks = 0
    @State private var deadDevice = false
    @State private var deadCheck: Timer?
    /// Loudest thing heard since this device was selected. A Bluetooth headset on
    /// the HFP path can be live but so quiet it never reaches the "heard you"
    /// threshold — indistinguishable, from the user's side, from a dead mic,
    /// because the waveform idles either way.
    @State private var maxLevel: Float = 0
    @State private var settled = false
    /// macOS asks ONCE per install. After a denial the prompt never reappears,
    /// so the button must stop pretending and send the user to System Settings.
    @State private var denied = AVCaptureDevice.authorizationStatus(for: .audio) == .denied
    /// Blocked by a profile or parental controls: "the user can't change the
    /// authorization status" (AVAuthorizationStatus.restricted, read
    /// 2026-12-06), so there is no switch to send them to.
    @State private var restricted = AVCaptureDevice.authorizationStatus(for: .audio) == .restricted
    /// Why the check could not start, when it could not.
    @State private var meterFailure: String?
    /// After a denial the grant happens in System Settings, which tells us
    /// nothing — without a poll the screen kept saying "switched off" after
    /// the user had switched it on.
    @State private var grantPoll: Timer?

    // "Can we listen?" read as surveillance (dogfood). This screen is a mic
    // CHECK, so it behaves like one: say hello, Jot hears you, it moves on.
    private var headline: String {
        if granted { return "Say hello." }
        if restricted { return "The mic is blocked on this Mac." }
        return denied ? "The mic is switched off." : "Turn on the mic."
    }
    private var sub: String {
        if heard { return "Heard you loud and clear." }
        if granted { return "\(AppIdentity.displayName) is listening — this just checks your mic." }
        if restricted {
            return "A setting managed for this Mac stops apps using the microphone, so it can't be turned on here. Whoever manages the Mac can allow it."
        }
        return denied
            ? "macOS only asks once. Turn \(AppIdentity.displayName) on under Privacy & Security → Microphone, then come back."
            : "macOS asks once. \(AppIdentity.displayName) only ever records while you're dictating."
    }

    var body: some View {
        ScreenScaffold(headline, sub) {
            VStack(spacing: JotUI.Spacing.m) {
                if granted {
                    ZStack {
                        WaveformView(level: level, processing: false)
                            .opacity(heard ? 0 : 1)
                        if heard {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 26))
                                .foregroundStyle(JotUI.Colors.success)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                    .frame(width: 200, height: 48)
                    .background(Capsule().fill(JotUI.Colors.surface).shadow(color: .black.opacity(0.15), radius: 10, y: 2))
                    .animation(JotMotion.expressiveDefaultSpatial, value: heard)
                    .onAppear(perform: startMeter)
                    .onDisappear(perform: stopMeter)
                    .onReceive(NotificationCenter.default.publisher(for: .onboardingWindowClosed)) { _ in
                        stopMeter() // window close bypasses onDisappear (audit #6)
                    }
                    // Always say what the mic is doing. The waveform breathes
                    // whether or not anything is arriving, so on its own it can
                    // never answer "is this working?".
                    if let status = micStatus {
                        Text(status.text)
                            .font(JotUI.TypeScale.labelSmall(grad: grad))
                            .foregroundStyle(status.bad ? JotUI.Colors.error : JotUI.Colors.onSurfaceVariant)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: 340)
                            .transition(.opacity)
                            .animation(JotMotion.defaultEffects, value: status.text)
                    }
                    if inputs.count > 1 {
                        Picker("", selection: Binding(
                            get: { selectedInput ?? AudioInputDevices.currentDefaultID() },
                            set: { newValue in
                                guard let newValue, newValue != selectedInput else { return }
                                selectedInput = newValue
                                // Moves the SYSTEM default, exactly like the menu
                                // bar picker and Control Center — Jot always
                                // records from the default rather than pinning a
                                // device, which kills the tap on macOS 26.
                                AudioInputDevices.setDefault(id: newValue)
                                // Re-arm: the level meter is bound to whatever was
                                // open when it started, so a switch has to restart
                                // it or the user watches the OLD mic.
                                heard = false
                                speechFrames = 0
                                stopMeter()
                                startMeter()
                            }
                        )) {
                            ForEach(inputs) { device in
                                Text(device.name).tag(Optional(device.id))
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(maxWidth: 260)
                        .font(JotUI.TypeScale.labelSmall(grad: grad))
                        // The menu bar's picker says this too: the choice is
                        // the Mac's, not only this app's.
                        Text("Sets your Mac's input device")
                            .font(JotUI.TypeScale.labelSmall(grad: grad))
                            .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                    }

                    // Speaking IS the continue gesture; the quiet link remains for
                    // silent environments and users who can't speak.
                    Button("Continue without speaking") { advance() }
                        .buttonStyle(.plain)
                        .font(JotUI.TypeScale.labelSmall(grad: grad))
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                } else if restricted {
                    Button("Continue without the mic", action: { advance() })
                        .buttonStyle(.bordered)
                } else {
                    // "Continue", not "Grant": the button before a system
                    // alert says it leads to one and does not word the answer
                    // (HIG, Privacy, pre-alert screens, read 2026-12-06).
                    PermissionCard(
                        icon: "mic.fill",
                        title: "Microphone",
                        granted: granted,
                        actionTitle: denied ? "Open Settings" : "Continue"
                    ) {
                        if denied {
                            NotificationCenter.default.post(name: .onboardingMakeRoom, object: nil)
                            NSWorkspace.shared.open(AccessibilityTrust.microphoneSettingsURL)
                        } else {
                            AVCaptureDevice.requestAccess(for: .audio) { ok in
                                Task { @MainActor in
                                    if ok { micGranted() }
                                    granted = ok
                                    denied = !ok
                                }
                            }
                        }
                    }
                    // Never a dead end: setup continues, and the menu bar keeps
                    // saying what is still missing.
                    Button("Skip for now", action: { advance() })
                        .buttonStyle(.plain)
                        .font(JotUI.TypeScale.labelSmall(grad: grad))
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                }
            }
        }
        .onAppear {
            inputs = AudioInputDevices.list()
            selectedInput = AudioInputDevices.currentDefaultID()
            startGrantPoll()
        }
        .onDisappear(perform: stopGrantPoll)
        .onReceive(NotificationCenter.default.publisher(for: .onboardingWindowClosed)) { _ in
            stopGrantPoll()
        }
        // Clicking back from System Settings is the moment the answer changed.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            checkGrant(bringForward: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .jotDefaultInputChanged).receive(on: RunLoop.main)) { _ in
            inputs = AudioInputDevices.list()
            selectedInput = AudioInputDevices.currentDefaultID()
        }
        .onChange(of: level) { _, value in
            // Sustained speech energy, not a door slam or chair scrape: ~150ms
            // above the speech threshold before it counts as "hello".
            guard !heard else { return }
            if value > 0.18 {
                speechFrames += 1
                if speechFrames >= 7 {
                    heard = true
                    advance(after: 0.9)
                }
            } else {
                speechFrames = max(0, speechFrames - 1)
            }
        }
    }

    private func startGrantPoll() {
        guard !granted, grantPoll == nil else { return }
        grantPoll = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            Task { @MainActor in checkGrant(bringForward: true) }
        }
    }

    private func checkGrant(bringForward: Bool) {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, !granted {
            micGranted()
            // They are standing in System Settings; bring the flow back so
            // the mic check is in front of them.
            if bringForward { NSApp.activate(ignoringOtherApps: true) }
            granted = true
            denied = false
        }
        if granted { stopGrantPoll() }
    }

    private func stopGrantPoll() {
        grantPoll?.invalidate()
        grantPoll = nil
    }

    /// Tells the app the mic just arrived. When Accessibility was granted
    /// before onboarding began, its screen never reports a change — this is
    /// then the only signal that setup is complete enough to start the key.
    private func micGranted() {
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "microphone")
    }

    private func advance(after delay: TimeInterval = 0) {
        guard !advancing else { return }
        advancing = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            stopMeter()
            onNext()
        }
    }

    /// What to tell the user about the input, in plain terms.
    private var micStatus: (text: String, bad: Bool)? {
        guard !heard else { return nil }
        let name = currentInputName ?? "this input"
        if let meterFailure {
            return ("The mic check couldn't start on \(name): \(meterFailure)", true)
        }
        if deadDevice {
            return ("No sound is reaching \(AppIdentity.displayName) from \(name). Pick a different input below.", true)
        }
        if maxLevel >= 0.06 {
            // Something is definitely arriving — say so, even before it is loud
            // enough to count as "hello".
            return ("Picking up sound from \(name) — keep going.", false)
        }
        if settled {
            return ("Barely hearing anything from \(name). Speak up, or pick a different input below.", true)
        }
        return ("Listening on \(name)…", false)
    }

    private var currentInputName: String? {
        let id = selectedInput ?? AudioInputDevices.currentDefaultID()
        return inputs.first { $0.id == id }?.name
    }

    private func startMeter() {
        meterTicks = 0
        deadDevice = false
        maxLevel = 0
        settled = false
        meterFailure = nil
        deadCheck?.invalidate()
        // Bluetooth inputs can take a second or two to negotiate before the first
        // buffer lands, so this waits well past the built-in mic's ~270ms.
        deadCheck = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: false) { _ in
            Task { @MainActor in
                if meterTicks == 0 { deadDevice = true }
                // Past this point "quiet" is a real observation, not just a mic
                // that has not warmed up yet.
                settled = true
                Log.ui.info("mic check on \(currentInputName ?? "?", privacy: .public): \(meterTicks) callbacks, peak \(maxLevel, format: .fixed(precision: 3))")
            }
        }
        let engine = AudioCaptureEngine()
        engine.onLevel = { value in
            Task { @MainActor in
                level = value
                meterTicks += 1
                maxLevel = max(maxLevel, value)
            }
        }
        // Removed before the write as well as after: the only way this file
        // outlives the check is a crash mid-check, and then the user's voice
        // sits in $TMPDIR outside retention and outside "Delete all history"
        // until the OS happens to sweep it.
        try? FileManager.default.removeItem(at: Self.micTestScratch)
        do {
            try engine.start(writingTo: Self.micTestScratch)
            meter = engine
        } catch {
            // Said, not swallowed: four seconds later the screen used to blame
            // the input device for a check that never began.
            Log.audio.error("onboarding mic check failed to start: \(error.localizedDescription, privacy: .public)")
            meterFailure = error.localizedDescription
            deadCheck?.invalidate()
            deadCheck = nil
        }
    }

    private func stopMeter() {
        // Fire-and-forget: the meter's audio is a scratch file nobody reads, and
        // the screen must never wait on teardown.
        if let engine = meter {
            Task.detached(priority: .utility) { _ = await engine.stop() }
        }
        meter = nil
        deadCheck?.invalidate()
        deadCheck = nil
        try? FileManager.default.removeItem(at: Self.micTestScratch)
    }

    /// One definition, so the write and both removals cannot drift apart.
    static let micTestScratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("onboarding-mic-test.caf")
}

private struct AccessibilityScreen: View {
    @Environment(\.colorScheme) private var scheme
    private var grad: CGFloat { scheme.typeGrade }
    let onNext: () -> Void
    /// Finishes setup with this still to do; the menu bar says so from then on.
    let onLater: () -> Void
    @State private var granted = AccessibilityTrust.isTrusted
    @State private var pollTimer: Timer?
    @State private var slowGrantTimer: Timer?
    @State private var slowGrant = false

    var body: some View {
        ScreenScaffold("Let it type for you.", "macOS needs your OK before \(AppIdentity.displayName) can place text at your cursor.") {
            VStack(spacing: JotUI.Spacing.m) {
                // The list's name changes between macOS releases, so it comes
                // from AccessibilityTrust — naming it anything else sends
                // people hunting for a row that is not there on their Mac.
                PermissionCard(icon: "keyboard", title: AccessibilityTrust.paneName, granted: granted) {
                    NotificationCenter.default.post(name: .onboardingMakeRoom, object: nil)
                    startSlowGrantTimer()
                    Task { await AccessibilityTrust.request() }
                }
                if !granted, let steps = AccessibilityTrust.grantSteps(appName: AppIdentity.displayName) {
                    // Where macOS raises no dialog of its own, these are the
                    // steps that dialog used to carry.
                    Text(steps)
                        .font(JotUI.TypeScale.labelSmall(grad: grad))
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                }
                if slowGrant && !granted {
                    // The old hint ("a relaunch may be needed") was wrong for
                    // the common case: a switch left ON for an earlier copy of
                    // the app, which no relaunch can fix. Clearing the record
                    // is the only thing that does.
                    VStack(spacing: JotUI.Spacing.xxs) {
                        Text("Already switched on? That switch is from an earlier copy of \(AppIdentity.displayName).")
                        Button("Clear it and grant again") {
                            Task { await AccessibilityTrust.clearStaleRecordAndRequest() }
                        }
                        .buttonStyle(.link)
                    }
                    .font(JotUI.TypeScale.labelSmall(grad: grad))
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                    .multilineTextAlignment(.center)
                    .transition(.opacity)
                }
                PrimaryButton(title: "Continue", disabled: !granted, action: onNext)
                if !granted {
                    // Never a dead end: a Mac whose owner cannot grant this
                    // (or will not yet) used to have only the red button.
                    Button("Set up later", action: onLater)
                        .buttonStyle(.plain)
                        .font(JotUI.TypeScale.labelSmall(grad: grad))
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                        .help("The dictation key stays off until this is granted. The menu bar icon takes you back here.")
                }
            }
            .animation(JotMotion.defaultEffects, value: slowGrant && !granted)
        }
        .onAppear {
            pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
                Task { @MainActor in recheck(bringForward: true) }
            }
        }
        .onDisappear(perform: stopTimers)
        .onReceive(NotificationCenter.default.publisher(for: .onboardingWindowClosed)) { _ in
            stopTimers()
        }
        // Clicking back from System Settings is the moment the answer changed.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            recheck(bringForward: false)
        }
    }

    private func recheck(bringForward: Bool) {
        let trusted = AccessibilityTrust.isTrusted
        if trusted, !granted {
            // Wake the engine NOW — otherwise the Try-It screen two steps
            // later is dead until relaunch (production pass 2).
            NotificationCenter.default.post(name: .gtSettingDidChange, object: "accessibility")
            // They are standing in System Settings right now. Bring the flow
            // back so the next step is in front of them rather than behind
            // whatever they were just using.
            if bringForward { NSApp.activate(ignoringOtherApps: true) }
        }
        granted = trusted
    }

    /// Counted from the click on Grant. Counted from the screen appearing, the
    /// "already switched on?" hint reached people who were still reading.
    private func startSlowGrantTimer() {
        guard slowGrantTimer == nil, !slowGrant else { return }
        slowGrantTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { _ in
            Task { @MainActor in slowGrant = true }
        }
    }

    private func stopTimers() {
        pollTimer?.invalidate()
        pollTimer = nil
        slowGrantTimer?.invalidate()
        slowGrantTimer = nil
    }
}

private struct GlobeKeyScreen: View {
    @Environment(\.colorScheme) private var scheme
    private var grad: CGFloat { scheme.typeGrade }
    let onNext: () -> Void
    @State private var fixed = !FnUsageAdvisor.currentGlobeKeyAction().conflictsWithFnHotkey
    @State private var pollTimer: Timer?

    var body: some View {
        ScreenScaffold("Make the 🌐 key yours.", "macOS currently uses the Globe key for its own shortcut. One switch and it's your dictation key.") {
            VStack(spacing: JotUI.Spacing.m) {
                VStack(alignment: .leading, spacing: JotUI.Spacing.xs) {
                    Text("In Keyboard settings, set:")
                        .font(JotUI.TypeScale.labelSmall(grad: grad))
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                    Text("Press 🌐 key to  →  Do Nothing")
                        .font(JotUI.TypeScale.title(grad: grad))
                        .foregroundStyle(JotUI.Colors.onSurface)
                }
                .padding(JotUI.Spacing.m)
                .background(RoundedRectangle(cornerRadius: JotUI.Radius.large).fill(JotUI.Colors.surface))

                if fixed {
                    Label("Done — the Globe key is yours", systemImage: "checkmark.circle.fill")
                        .font(JotUI.TypeScale.body(grad: grad))
                        .foregroundStyle(JotUI.Colors.success)
                } else {
                    Button("Open Keyboard Settings") {
                        NotificationCenter.default.post(name: .onboardingMakeRoom, object: nil)
                        NSWorkspace.shared.open(FnUsageAdvisor.keyboardSettingsURL)
                    }
                    .buttonStyle(.bordered)
                }

                if FnUsageAdvisor.karabinerIsPresent() {
                    Text("Karabiner-Elements is on this Mac — if fn doesn't respond, add \(AppIdentity.displayName) to its exclusions.")
                        .font(JotUI.TypeScale.labelSmall(grad: grad))
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                        .multilineTextAlignment(.center)
                }

                PrimaryButton(title: fixed ? "Continue" : "Skip for now", action: onNext)
            }
        }
        .onAppear {
            pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
                Task { @MainActor in
                    fixed = !FnUsageAdvisor.currentGlobeKeyAction().conflictsWithFnHotkey
                }
            }
        }
        .onDisappear {
            pollTimer?.invalidate()
            pollTimer = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .onboardingWindowClosed)) { _ in
            pollTimer?.invalidate()
            pollTimer = nil
        }
    }
}

/// Teach the product, not just prove it works (dogfood): the three gestures,
/// with the user's ACTUAL configured key, before the hands-on Try It.
private struct HowToScreen: View {
    @Environment(\.colorScheme) private var scheme
    private var grad: CGFloat { scheme.typeGrade }
    let onNext: () -> Void
    /// Chosen here as well as in Settings: a keyboard with no fn key the Mac
    /// can see left its owner at Try It with a key that could never arrive.
    @State private var key = SettingsStore().hotkeyKey
    private var keyName: String { key.displayName }

    var body: some View {
        ScreenScaffold("Talk to \(AppIdentity.displayName).", "Three gestures — that's the whole product.") {
            VStack(spacing: JotUI.Spacing.m) {
                VStack(alignment: .leading, spacing: JotUI.Spacing.s) {
                    gestureRow(keys: [keyName], title: "Hold and talk",
                               detail: "Release, and polished text lands at your cursor.")
                    gestureRow(keys: [keyName, "space"], title: "Go hands-free",
                               detail: "Tap Space while holding — talk as long as you like, tap \(keyName) to finish.")
                    gestureRow(keys: ["esc"], title: "Changed your mind",
                               detail: "Cancels the dictation. Long recordings are kept in History.")
                }
                .padding(JotUI.Spacing.m)
                .background(RoundedRectangle(cornerRadius: JotUI.Radius.large).fill(JotUI.Colors.surface)
                    .shadow(color: .black.opacity(0.1), radius: 12, y: 2))
                Picker("Dictation key", selection: $key) {
                    ForEach(HotkeyKey.allCases, id: \.self) { option in
                        Text(option.displayName).tag(option)
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 260)
                .onChange(of: key) { _, chosen in SettingsStore().setHotkeyKey(chosen) }
                Text("No fn or Globe key on your keyboard? Pick another one.")
                    .font(JotUI.TypeScale.labelSmall(grad: grad))
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                PrimaryButton(title: "Got it", action: onNext)
            }
        }
    }

    private func gestureRow(keys: [String], title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: JotUI.Spacing.s) {
            HStack(spacing: 4) {
                ForEach(keys, id: \.self) { key in
                    keycap(key)
                }
            }
            .frame(width: 132, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(JotUI.TypeScale.body(grad: grad))
                    .foregroundStyle(JotUI.Colors.onSurface)
                Text(detail)
                    .font(JotUI.TypeScale.labelSmall(grad: grad))
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func keycap(_ label: String) -> some View {
        Text(label)
            .font(JotUI.TypeScale.code)
            .foregroundStyle(JotUI.Colors.onSurface)
            .fixedSize()
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(JotUI.Colors.surfaceContainer)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(JotUI.Colors.outlineVariant.opacity(0.6), lineWidth: 1))
            )
    }
}

private struct TryItScreen: View {
    @Environment(\.colorScheme) private var scheme
    private var grad: CGFloat { scheme.typeGrade }
    let onNext: () -> Void
    var latestRecord: () -> DictationRecord? = { nil }
    @State private var text = ""
    @State private var celebrated = false
    @State private var revealRaw: String?
    @State private var revealClean: String?
    @State private var fetchTask: Task<Void, Never>?
    /// Only a dictation started on THIS screen may be revealed — the latest
    /// History row is otherwise whatever the user said last week, and typing
    /// into the field by hand used to put it on screen as "You said".
    @State private var appearedAt = Date()
    @FocusState private var fieldFocused: Bool

    /// What is still missing for a dictation to work, said here: an empty
    /// field with no reason given reads as a broken app.
    private var blocker: String? {
        if !AccessibilityTrust.isTrusted {
            return "The dictation key is off until \(AccessibilityTrust.paneName) is granted. Go back a few steps, or finish and use the menu bar icon."
        }
        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            return "The microphone isn't allowed yet, so nothing can be heard. Go back to the mic step to turn it on."
        }
        if !SettingsStore().hasTranscriptionKey {
            return "No transcription service is set up yet, so a dictation is saved to History instead of typed. Go back to choose one, or add it later in Settings."
        }
        return nil
    }

    private let keyName = SettingsStore().hotkeyKey.displayName
    private var hasWords: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private static let script = "Let's schedule the meeting for 1pm — actually, no, make it 2pm."

    var body: some View {
        ScreenScaffold("Try it.", "Hold \(keyName) and change your mind mid-sentence:") {
            VStack(spacing: JotUI.Spacing.s) {
                if let blocker {
                    Text(blocker)
                        .font(JotUI.TypeScale.labelSmall(grad: grad))
                        .foregroundStyle(JotUI.Colors.error)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 400)
                }
                if revealRaw == nil {
                    Text("“\(Self.script)”")
                        .font(JotUI.TypeScale.body(grad: grad))
                        .italic()
                        .foregroundStyle(JotUI.Colors.onSurface)
                        .padding(.horizontal, JotUI.Spacing.m)
                        .padding(.vertical, JotUI.Spacing.xs)
                        .background(Capsule().fill(JotUI.Colors.surfaceContainer))
                    Text("(or say anything you like)")
                        .font(JotUI.TypeScale.labelSmall(grad: grad))
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                }
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $text)
                        .focused($fieldFocused)
                        .font(JotUI.TypeScale.bodyLarge(grad: grad))
                        .scrollContentBackground(.hidden)
                        .padding(JotUI.Spacing.s)
                        .frame(width: 400, height: 96)
                        .background(RoundedRectangle(cornerRadius: JotUI.Radius.large).fill(JotUI.Colors.surface))
                        .overlay(RoundedRectangle(cornerRadius: JotUI.Radius.large).strokeBorder(JotUI.Colors.outlineVariant.opacity(0.4), lineWidth: 1))
                    if text.isEmpty {
                        Text("Your words will land here.")
                            .font(JotUI.TypeScale.bodyLarge(grad: grad))
                            .foregroundStyle(JotUI.Colors.onSurfaceVariant.opacity(0.6))
                            .padding(JotUI.Spacing.m)
                            .allowsHitTesting(false)
                    }
                }
                if let raw = revealRaw, let clean = revealClean {
                    // The reveal: what the pipeline actually did to their words —
                    // real record data, shown only when a real difference exists.
                    // The two rows ARE the story — no caption needed.
                    VStack(alignment: .leading, spacing: 3) {
                        revealRow(label: "You said", value: raw, emphasized: false)
                        revealRow(label: "\(AppIdentity.displayName) wrote", value: clean, emphasized: true)
                    }
                    .padding(JotUI.Spacing.s)
                    .frame(width: 400, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: JotUI.Radius.medium).fill(JotUI.Colors.surfaceContainer))
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if celebrated {
                    ConfettiBurst()
                        .frame(height: 40)
                    Text("You just dictated \(text.split(separator: " ").count) words. That's the whole trick.")
                        .font(JotUI.TypeScale.body(grad: grad))
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                }
                // Words in the field = the moment to move forward. Skipping is a
                // quiet option only while it's empty (dogfood: "Skip for now"
                // lingering after success wasn't helpful).
                if hasWords {
                    PrimaryButton(title: "Continue", action: onNext)
                } else {
                    Button("Skip for now", action: onNext)
                        .buttonStyle(.plain)
                        .font(JotUI.TypeScale.body(grad: grad))
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                        .padding(.vertical, JotUI.Spacing.s)
                }
            }
            .animation(JotMotion.expressiveDefaultSpatial, value: revealRaw)
        }
        .onChange(of: text) { _, _ in
            if hasWords, fetchTask == nil {
                fetchReveal()
            }
        }
        .onAppear {
            appearedAt = Date()
            // Words land at the cursor, so the cursor is put here: without a
            // click into the field they had nowhere to go.
            fieldFocused = true
            // Every earlier activation trigger can miss (key, mic and
            // Accessibility all granted before setup began) — this screen is
            // useless without a live key, so make sure there is one.
            NotificationCenter.default.post(name: .gtSettingDidChange, object: "tryIt")
        }
        .onDisappear {
            fetchTask?.cancel()
            fetchTask = nil
        }
    }

    private func revealRow(label: String, value: String, emphasized: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: JotUI.Spacing.xs) {
            Text(label)
                .font(JotUI.TypeScale.labelSmall(grad: grad))
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                .frame(width: 62, alignment: .trailing)
            Text(value)
                .font(emphasized ? JotUI.TypeScale.body(grad: grad) : JotUI.TypeScale.labelSmall(grad: grad))
                .italic(!emphasized)
                .foregroundStyle(emphasized ? JotUI.Colors.onSurface : JotUI.Colors.onSurfaceVariant)
                .lineLimit(2)
        }
    }

    /// The record lands moments after the text does — fetch with one retry, and
    /// only show the card when their words genuinely changed.
    ///
    /// The left-hand row used to be `record.rawTranscript`, which worked only
    /// while a second model did the cleanup — with native smart transcription
    /// raw and cleaned are the same string, the predicate is always false, and
    /// the single best moment in onboarding silently stops happening.
    ///
    /// So the reference is now the script this screen already put in front of
    /// them, used only when they actually read it. That is both honest and a
    /// stronger demo: the left row is the messy sentence they were asked to say,
    /// the right row is what landed. Falls back to the raw≠clean rule when they
    /// said something of their own.
    private func fetchReveal() {
        fetchTask = Task { @MainActor in
            for delay in [0.4, 1.0] {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                guard let record = latestRecord(), record.startedAt >= appearedAt,
                      let clean = record.cleanedTranscript, !clean.isEmpty else { continue }
                // A dictation made on this screen, and only that: two words
                // typed by hand used to earn "You just dictated 2 words".
                celebrated = true

                if let raw = record.rawTranscript, Self.normalized(raw) != Self.normalized(clean) {
                    revealRaw = raw
                    revealClean = clean
                    return
                }
                // They read the script: show it against what Jot wrote, but only
                // if the result is actually shorter — otherwise there is no
                // change of mind to reveal and the celebration is the honest UI.
                if Self.readTheScript(clean), clean.count < Self.script.count {
                    revealRaw = Self.script
                    revealClean = clean
                    return
                }
            }
            // Nothing from this screen yet (they typed, or the row is late):
            // let the next change in the field look again.
            if !Task.isCancelled { fetchTask = nil }
        }
    }

    /// Did they say roughly the scripted sentence? Compared on the tail — the
    /// script's ending ("make it 2pm") survives cleanup, while its middle is
    /// exactly what gets collapsed away.
    private static func readTheScript(_ cleaned: String) -> Bool {
        let words = normalized(cleaned).split(separator: " ")
        guard words.count >= 3 else { return false }
        return normalized(cleaned).contains("2pm") || normalized(cleaned).contains("2 pm")
    }

    private static func normalized(_ s: String) -> String {
        s.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

private struct DoneScreen: View {
    @Environment(\.colorScheme) private var scheme
    private var grad: CGFloat { scheme.typeGrade }
    let onFinish: () -> Void
    // Default ON the first time — consent by visibility. On a re-run it shows
    // what is actually set: pre-ticked regardless, finishing setup again used
    // to switch back on a login item the user had turned off.
    @State private var launchAtLogin = SettingsStore().hasCompletedOnboarding
        ? SMAppService.mainApp.status == .enabled
        : true

    var body: some View {
        ScreenScaffold("You're set.", "\(AppIdentity.displayName) lives in your menu bar now. Hold \(SettingsStore().hotkeyKey.displayName) anywhere and start talking.") {
            VStack(spacing: JotUI.Spacing.m) {
                // Same voice as the scaffold's subtitle — two type sizes on the
                // page total (display + body), never three.
                // "strips your ums" read as jargon to a first-time user (Kat,
                // from the wild) — name the filler words plainly instead.
                Text("It removes filler words like \"umm\" and \"uhh\", follows your change of mind, and takes \"new paragraph\" literally. Teach it your jargon in Settings → Dictionary.")
                    .font(JotUI.TypeScale.body(grad: grad))
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 480)
                Toggle("Start \(AppIdentity.displayName) at login", isOn: $launchAtLogin)
                    .toggleStyle(.checkbox)
                PrimaryButton(title: "Start dictating") {
                    let enabled = SMAppService.mainApp.status == .enabled
                    do {
                        if launchAtLogin, !enabled {
                            try SMAppService.mainApp.register()
                        } else if !launchAtLogin, enabled {
                            // Re-run onboarding + uncheck must actually disable it.
                            try SMAppService.mainApp.unregister()
                        }
                    } catch {
                        // Dev/translocated builds throw routinely — never block
                        // finishing onboarding on the login item.
                        Log.ui.error("onboarding launch-at-login failed: \(error)")
                    }
                    // Registered but waiting on the user: macOS wants it allowed
                    // in Login Items, and says nothing unless the list is shown
                    // (SMAppService.Status.requiresApproval, read 2026-12-06).
                    if launchAtLogin, SMAppService.mainApp.status == .requiresApproval {
                        SMAppService.openSystemSettingsLoginItems()
                    }
                    onFinish()
                }
            }
        }
    }
}

/// Four-color confetti — onboarding only (Reduce Motion gets a static card).
/// Each piece is thrown up and out on its own angle and falls back under
/// gravity, spinning as it goes. The old version slid two dozen dots along
/// straight lines to modulo-spaced offsets and read as a grid fading out.
private struct ConfettiBurst: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var progress: CGFloat = 0

    /// Fixed per-piece throws: deterministic, so every run looks the same and
    /// the burst is fanned evenly rather than clumped by a random generator.
    private struct Piece {
        let angle: Double
        let reach: CGFloat
        let spin: Double
        let color: Color
        let isBar: Bool
    }

    private static let pieces: [Piece] = (0..<JotUI.Onboarding.confettiCount).map { i in
        let count = Double(JotUI.Onboarding.confettiCount)
        // Fan across the upper half-circle, every piece slightly perturbed.
        let angle = Double.pi * (Double(i) + 0.5) / count + sin(Double(i) * 12.9898) * 0.12
        let reach = JotUI.Onboarding.confettiReach * CGFloat(0.55 + 0.45 * abs(sin(Double(i) * 78.233)))
        return Piece(
            angle: angle,
            reach: reach,
            spin: (i.isMultiple(of: 2) ? 1 : -1) * Double(180 + (i * 47) % 360),
            color: JotUI.Colors.brandQuad[i % 4],
            isBar: i.isMultiple(of: 3)
        )
    }

    var body: some View {
        if reduceMotion {
            HStack(spacing: 4) {
                ForEach(0..<4, id: \.self) { i in
                    Circle().fill(JotUI.Colors.brandQuad[i]).frame(width: 8, height: 8)
                }
            }
        } else {
            ZStack {
                ForEach(Self.pieces.indices, id: \.self) { i in
                    let piece = Self.pieces[i]
                    RoundedRectangle(cornerRadius: piece.isBar ? 1 : JotUI.Onboarding.confettiSize / 2)
                        .fill(piece.color)
                        .frame(
                            width: piece.isBar ? JotUI.Onboarding.confettiSize / 2 : JotUI.Onboarding.confettiSize,
                            height: JotUI.Onboarding.confettiSize
                        )
                        .modifier(ConfettiFlight(piece: piece, progress: progress))
                        .opacity(Double(1 - progress))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear {
                withAnimation(.linear(duration: JotMotion.confettiDuration)) {
                    progress = 1
                }
            }
        }
    }

    /// One piece's ballistic arc: launched fast and easing out, rising and then
    /// pulled back down by gravity, spinning about its own centre.
    private struct ConfettiFlight: GeometryEffect {
        let piece: Piece
        var progress: CGFloat

        var animatableData: CGFloat {
            get { progress }
            set { progress = newValue }
        }

        func effectValue(size: CGSize) -> ProjectionTransform {
            let t = progress
            let travel = 1 - (1 - t) * (1 - t)               // ease-out launch
            let x = cos(piece.angle) * piece.reach * travel
            let rise = -sin(piece.angle) * piece.reach * travel
            let gravity = piece.reach * 0.9 * t * t           // pulls the arc back down
            let spin = Angle.degrees(piece.spin * Double(t)).radians
            let transform = CGAffineTransform(translationX: size.width / 2, y: size.height / 2)
                .rotated(by: spin)
                .translatedBy(x: -size.width / 2, y: -size.height / 2)
            return ProjectionTransform(transform.concatenating(
                CGAffineTransform(translationX: x, y: rise + gravity)
            ))
        }
    }
}

import ServiceManagement
