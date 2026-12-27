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

/// First-launch onboarding: welcome → service → mic → accessibility → how to →
/// Globe key → try it → done.
@MainActor
final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    private var onClosed: (() -> Void)?

    convenience init(
        resuming: Bool = true,
        onFinished: @escaping () -> Void,
        onClosed: @escaping () -> Void,
        latestRecord: @escaping () -> DictationRecord? = { nil },
        dictationKeyLive: @escaping () -> Bool = { false }
    ) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = ""
        window.titlebarAppearsTransparent = true
        window.setContentSize(NSSize(width: 640, height: 560))
        window.center()
        // Float above System Settings while permissions are being granted so an
        // accessory app (no Dock icon / Cmd-Tab) never disappears behind it.
        window.level = .floating
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.contentView = NSHostingView(
            rootView: OnboardingFlow(
                start: resuming ? OnboardingPolicy.savedStep() : .welcome,
                onFinished: {
                    OnboardingPolicy.forgetSavedStep()
                    onFinished()
                },
                onMakeRoom: { [weak window] in Self.moveAside(window) },
                latestRecord: latestRecord,
                dictationKeyLive: dictationKeyLive
            )
            .frame(width: 640, height: 560)
        )
        self.init(window: window)
        self.onClosed = onClosed
        window.delegate = self
    }

    /// System Settings opens in the middle of the screen where this floating
    /// window sits; step to the right edge so it stays in sight beside the list.
    private static func moveAside(_ window: NSWindow?) {
        guard let window, let area = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        window.setFrameOrigin(NSPoint(
            x: area.maxX - window.frame.width - JotUI.Spacing.l,
            y: area.midY - window.frame.height / 2
        ))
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

private struct OnboardingFlow: View {
    let onFinished: () -> Void
    let onMakeRoom: () -> Void
    let latestRecord: () -> DictationRecord?
    let dictationKeyLive: () -> Bool
    private let settings = ObservableSettings.shared

    init(
        start: OnboardingStep,
        onFinished: @escaping () -> Void,
        onMakeRoom: @escaping () -> Void,
        latestRecord: @escaping () -> DictationRecord?,
        dictationKeyLive: @escaping () -> Bool
    ) {
        self.onFinished = onFinished
        self.onMakeRoom = onMakeRoom
        self.latestRecord = latestRecord
        self.dictationKeyLive = dictationKeyLive
        _screen = State(initialValue: start)
        _backStack = State(initialValue: OnboardingPolicy.initialBackStack(
            before: start,
            hotkeyKey: SettingsStore().hotkeyKey,
            globeKeyConflicts: FnUsageAdvisor.globeKeyConflictsWithFn
        ))
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var screen: OnboardingStep
    @State private var backStack: [OnboardingStep]
    @State private var forward = true

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: JotUI.Spacing.l)
            currentScreen
                .frame(maxWidth: 480)
                .transition(reduceMotion ? .opacity : .asymmetric(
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
                        .jotFont(.body)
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
        .animation(reduceMotion ? JotMotion.reducedMotion : JotMotion.expressiveDefaultSpatial, value: screen)
        .onChange(of: screen) { _, shown in
            OnboardingPolicy.saveStep(shown)
        }
        .onReceive(NotificationCenter.default.publisher(for: .onboardingJumpToScreen)) { note in
            if let target = note.object as? OnboardingStep {
                backStack = OnboardingPolicy.initialBackStack(
                    before: target,
                    hotkeyKey: SettingsStore().hotkeyKey,
                    globeKeyConflicts: FnUsageAdvisor.globeKeyConflictsWithFn
                )
                show(target, forward: true)
            }
        }
    }

    @ViewBuilder
    private var currentScreen: some View {
        switch screen {
        case .welcome: WelcomeScreen(onNext: advance)
        case .apiKey: ServiceSetupScreen(onNext: advance)
        case .microphone: MicScreen(onNext: advance, onMakeRoom: onMakeRoom)
        case .accessibility: AccessibilityScreen(onNext: advance, onMakeRoom: onMakeRoom)
        case .howTo: HowToScreen(onNext: advance)
        case .globeKey: GlobeKeyScreen(onNext: advance, onMakeRoom: onMakeRoom)
        case .tryIt: TryItScreen(onNext: advance, latestRecord: latestRecord, dictationKeyLive: dictationKeyLive)
        case .done: DoneScreen(onFinish: onFinished)
        }
    }

    private func advance() {
        let next = OnboardingPolicy.nextStep(
            after: screen,
            hotkeyKey: SettingsStore().hotkeyKey,
            globeKeyConflicts: FnUsageAdvisor.globeKeyConflictsWithFn
        )
        backStack.append(screen)
        show(next, forward: true)
    }

    private func goBack() {
        guard let previous = backStack.popLast() else { return }
        show(previous, forward: false)
    }

    /// Flip `forward` a tick before changing `screen` so the leaving screen adopts
    /// the new slide direction.
    private func show(_ target: OnboardingStep, forward: Bool) {
        guard forward != self.forward else {
            screen = target
            return
        }
        self.forward = forward
        Task { @MainActor in screen = target }
    }

    /// Only the steps this user goes through, so the count never jumps.
    private var progressDots: some View {
        let steps = OnboardingPolicy.visibleSteps(
            current: screen,
            hotkeyKey: settings.hotkeyKey,
            globeKeyConflicts: FnUsageAdvisor.globeKeyConflictsWithFn
        )
        let position = (steps.firstIndex(of: screen) ?? 0) + 1
        return HStack(spacing: JotUI.Spacing.xs) {
            ForEach(steps, id: \.rawValue) { s in
                Capsule()
                    .fill(s == screen ? JotUI.Colors.primary : JotUI.Colors.outlineVariant)
                    .frame(
                        width: s == screen ? JotUI.Onboarding.activeDotWidth : JotUI.Onboarding.dotSize,
                        height: JotUI.Onboarding.dotSize
                    )
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(position) of \(steps.count)")
    }
}

// MARK: - Shared pieces

private struct ScreenScaffold<Content: View>: View {
    let headline: String
    let body_: String
    let content: Content

    init(_ headline: String, _ body: String, @ViewBuilder content: () -> Content) {
        self.headline = headline
        self.body_ = body
        self.content = content()
    }

    var body: some View {
        VStack(spacing: JotUI.Spacing.l) {
            Text(headline)
                .jotFont(.display)
                .foregroundStyle(JotUI.Colors.onSurface)
                .multilineTextAlignment(.center)
            Text(body_)
                .jotFont(.body)
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            content
        }
    }
}

private struct PrimaryButton: View {
    let title: String
    var disabled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .jotFont(.title)
                // Disabled keeps legible contrast over its grey container in dark mode.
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

private struct SecondaryButton: View {
    let title: String
    var style: JotTextStyle = .labelSmall
    var tint: Color = JotUI.Colors.onSurfaceVariant
    let action: () -> Void

    var body: some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .jotFont(style)
            .foregroundStyle(tint)
    }
}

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
    let icon: String
    let title: String
    let granted: Bool
    var actionTitle = "Grant"
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: JotUI.Spacing.s) {
            Image(systemName: icon)
                .font(.system(size: 18))
                .foregroundStyle(granted ? JotUI.Colors.success : JotUI.Colors.primary)
                .frame(width: 28)
            Text(title)
                .jotFont(.body)
                .foregroundStyle(JotUI.Colors.onSurface)
            Spacer()
            if granted {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(JotUI.Colors.success)
                    .transition(reduceMotion ? AnyTransition.opacity : .scale.combined(with: .opacity))
            } else {
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
            }
        }
        .padding(JotUI.Spacing.m)
        .background(RoundedRectangle(cornerRadius: JotUI.Radius.large).fill(JotUI.Colors.surface))
        .overlay(RoundedRectangle(cornerRadius: JotUI.Radius.large).strokeBorder(JotUI.Colors.outlineVariant.opacity(0.3), lineWidth: 1))
        .animation(reduceMotion ? JotMotion.reducedMotion : JotMotion.expressiveFastSpatial, value: granted)
    }
}

// MARK: - Screens

private struct WelcomeScreen: View {
    let onNext: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var demoLevel: Float = 0
    @State private var heardShown = ""
    @State private var cleanShown = ""

    private static let heardLine = "um so let's meet at 1pm… actually no, 2pm"
    private static let cleanLine = "Let's meet at 2pm."

    var body: some View {
        ScreenScaffold("Speak. It types.", "Hold a key, say the thing, and polished text lands wherever your cursor is.") {
            VStack(spacing: JotUI.Spacing.m) {
                WaveformView(level: demoLevel, processing: false)
                    .frame(width: 200, height: JotUI.Pill.height)
                    .gtGlassCapsule()
                demoText
                    .frame(width: 420, height: JotUI.Pill.height)
                PrimaryButton(title: "Get started", action: onNext)
            }
        }
        .task(id: reduceMotion) {
            guard !reduceMotion else { return }
            while !Task.isCancelled {
                heardShown = ""; cleanShown = ""
                for char in Self.heardLine {
                    guard !Task.isCancelled else { return }
                    heardShown.append(char)
                    demoLevel = Float.random(in: 0.35...0.8)
                    try? await Task.sleep(for: .milliseconds(38))
                }
                demoLevel = 0.08
                try? await Task.sleep(for: .milliseconds(450))
                for char in Self.cleanLine {
                    guard !Task.isCancelled else { return }
                    cleanShown.append(char)
                    try? await Task.sleep(for: .milliseconds(30))
                }
                try? await Task.sleep(for: .milliseconds(2400))
            }
        }
    }

    private var demoText: some View {
        let heard = reduceMotion ? Self.heardLine : heardShown
        let clean = reduceMotion ? Self.cleanLine : cleanShown
        return VStack(spacing: JotUI.Settings.lineGap) {
            Text(heard.isEmpty ? " " : "“\(heard)”")
                .jotFont(.labelSmall)
                .italic()
                .foregroundStyle(JotUI.Colors.onSurfaceVariant.opacity(!reduceMotion && !clean.isEmpty ? 0.45 : 1))
            Text(clean.isEmpty ? " " : clean)
                .jotFont(.body)
                .foregroundStyle(JotUI.Colors.onSurface)
        }
        // The typewriter IS the animation; inherited transitions ghost characters.
        .transaction { if !reduceMotion { $0.animation = nil } }
    }
}

private struct ServiceSetupScreen: View {
    typealias Provider = SettingsStore.TranscriptionProvider
    let onNext: () -> Void

    private enum SaveState: Equatable {
        case idle, validating
        case invalid(String?)
        case saveFailed
        case savedUnverified
        case savedNoModelAccess
    }

    private let settings = ObservableSettings.shared
    private let downloads = ModelDownloads.shared

    @State private var provider = SettingsStore().transcriptionProvider
    @State private var key = ""
    @State private var resource = SettingsStore().microsoftResource
    @State private var saveState: SaveState = .idle
    @State private var replacing = false
    @State private var variant = SettingsStore().parakeetVariant
    @State private var preparing = false
    /// Cancelled when the screen goes (Back stays usable while a key is
    /// checked), so a check that finishes later saves nothing and moves no one.
    @State private var saveTask: Task<Void, Never>?

    private var stored: Bool {
        _ = settings.revision
        return provider == .parakeet
            ? ParakeetModel.isInstalled(variant)
            : provider.keychainAccount.map(KeychainStore.hasKey) ?? false
    }
    private var showingField: Bool { !stored || replacing }
    private var cleanedKey: String { APIKeyText.clean(key) }
    private var resourceProblem: String? {
        provider == .microsoft ? Microsoft.resourceNameProblem(resource) : nil
    }
    private var canSave: Bool { !cleanedKey.isEmpty && resourceProblem == nil }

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
        .onAppear { Task { preparing = await ParakeetModel.isPreparing() } }
        .onDisappear { saveTask?.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: .parakeetReadinessDidChange).receive(on: RunLoop.main)) { note in
            preparing = note.object as? ParakeetModel.Readiness == .preparing
        }
        .onChange(of: provider) { _, _ in
            key = ""
            saveState = .idle
            replacing = false
            downloads.clearFailure(.parakeet)
        }
    }

    private var serviceGrid: some View {
        LazyVGrid(
            columns: [GridItem(.flexible(), spacing: JotUI.Spacing.xs), GridItem(.flexible(), spacing: JotUI.Spacing.xs)],
            spacing: JotUI.Spacing.xs
        ) {
            ForEach(Provider.offered, id: \.self) { option in
                ServiceChoice(provider: option, selected: option == provider) {
                    guard saveState != .validating, !downloads.isRunning(.parakeet) else { return }
                    withAnimation(JotMotion.fastEffects) { provider = option }
                }
            }
        }
    }

    private var onDeviceSetup: some View {
        VStack(spacing: JotUI.Spacing.xs) {
            Label("Runs on this Mac — no key to enter", systemImage: "checkmark.circle.fill")
                .jotFont(.body)
                .foregroundStyle(JotUI.Colors.success)
            CaptionText(
                provider == .appleSpeech
                    ? "macOS supplies the model. If your language isn't on this Mac yet, Settings → Transcription asks macOS for it."
                    : "Choose which model to use, and download it, in Settings → Transcription.",
                alignment: .center
            )
            PrimaryButton(title: "Continue") {
                choose()
                onNext()
            }
        }
    }

    private var keySetup: some View {
        VStack(spacing: JotUI.Spacing.xs) {
            if !showingField {
                Label("\(provider.displayName) key already in your Keychain", systemImage: "checkmark.circle.fill")
                    .jotFont(.body)
                    .foregroundStyle(JotUI.Colors.success)
                SecondaryButton(title: "Use a different key") {
                    replacing = true
                    key = ""
                    saveState = .idle
                }
            } else {
                if provider == .microsoft {
                    TextField("Azure resource name", text: $resource)
                        .textFieldStyle(.roundedBorder)
                        .font(JotUI.TypeScale.code)
                    if !resource.isEmpty, let resourceProblem {
                        CaptionText(resourceProblem, isError: true, alignment: .center)
                    }
                }
                SecureField("Paste your \(provider.displayName) API key", text: $key)
                    .textFieldStyle(.roundedBorder)
                    .font(JotUI.TypeScale.code)
                    .onSubmit { if canSave { save() } }
                if case .invalid(let rejection) = saveState {
                    if let problem = APIKeyText.problem(cleanedKey) {
                        CaptionText(problem, isError: true, alignment: .center)
                    } else {
                        CaptionText(
                            rejection.map { "That key was rejected: \($0)" } ?? "That key didn't work — check it and try again.",
                            isError: true, alignment: .center
                        )
                    }
                }
                if saveState == .saveFailed {
                    CaptionText("Couldn't save to your Mac's Keychain — try again.", isError: true, alignment: .center)
                }
                if let page = provider.keyPage {
                    Link("Get a \(provider.displayName) key", destination: page).jotFont(.labelSmall)
                }
            }
            if saveState == .savedUnverified {
                CaptionText("Couldn't reach \(provider.displayName) to check this key — saved it anyway. Your first dictation will tell you for sure.", alignment: .center)
            }
            if saveState == .savedNoModelAccess {
                CaptionText("That key works, but it can't reach Gemini's transcription model yet. You can finish setup — ask for access, then try a dictation.", isError: true, alignment: .center)
            }
            if saveState == .validating {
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
                if showingField { SecondaryButton(title: "I'll add it later", action: onNext) }
            }
        }
    }

    private func save() {
        guard saveState != .validating, let account = provider.keychainAccount else { return }
        let candidate = cleanedKey
        let chosen = provider
        guard APIKeyText.problem(candidate) == nil else {
            saveState = .invalid(nil)
            return
        }
        saveState = .validating
        let azureResource = resource
        saveTask = Task {
            let check = await ProviderServices.validate(chosen, key: candidate, microsoftResource: azureResource)
            guard !Task.isCancelled else { return }
            if case .rejected(let detail) = check {
                saveState = .invalid(detail)
                return
            }
            var noModelAccess = false
            if chosen == .gemini, check == .valid {
                let config = SettingsStore().geminiConfig
                noModelAccess = await GeminiClient(apiKey: { candidate }).modelAccessDenied(
                    model: config.transcribeModel, endpoint: config.endpoint
                )
            }
            guard !Task.isCancelled else { return }
            guard KeychainStore.saveAPIKey(candidate, account: account) else {
                saveState = .saveFailed
                return
            }
            // Save the resource with the key, not before a rejected check.
            if chosen == .microsoft { SettingsStore().setMicrosoftResource(azureResource) }
            choose()
            replacing = false
            // Both warnings need reading — let Continue be the user's call.
            if noModelAccess {
                saveState = .savedNoModelAccess
                return
            }
            if check == .unreachable {
                saveState = .savedUnverified
                return
            }
            saveState = .idle
            onNext()
        }
    }

    private var parakeetSetup: some View {
        VStack(spacing: JotUI.Spacing.xs) {
            Picker("Model", selection: $variant) {
                ForEach(ParakeetVariant.allCases, id: \.self) { option in
                    Text(option.displayName).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(downloads.isRunning(.parakeet))
            .onChange(of: variant) { _, chosen in
                SettingsStore().setParakeetVariant(chosen)
                downloads.clearFailure(.parakeet)
            }
            CaptionText("\(variant.summary) · \(variant.downloadSize)", alignment: .center)

            if downloads.isRunning(.parakeet) {
                let fraction = downloads.progress(.parakeet) ?? 0
                ProgressView(value: fraction)
                Text("Downloading from Hugging Face — \(fraction.formatted(.percent.precision(.fractionLength(0))))")
                    .jotFont(.labelSmall)
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                    .monospacedDigit()
                SecondaryButton(title: "Continue while it downloads", tint: JotUI.Colors.primary) {
                    choose()
                    onNext()
                }
            } else if stored {
                Label("\(variant.displayName) is on this Mac", systemImage: "checkmark.circle.fill")
                    .jotFont(.body)
                    .foregroundStyle(JotUI.Colors.success)
                if preparing {
                    HStack(spacing: JotUI.Spacing.xs) {
                        ProgressView().controlSize(.small)
                        CaptionText("Getting it ready for the Neural Engine — one time only, a minute or two. You can carry on.", alignment: .center)
                    }
                }
                PrimaryButton(title: "Continue") {
                    choose()
                    onNext()
                }
            } else {
                if downloads.failure(.parakeet) != nil {
                    CaptionText("The download didn't finish — check your connection and try again.", isError: true, alignment: .center)
                }
                PrimaryButton(title: "Download \(variant.displayName)") {
                    let chosen = variant
                    choose()
                    downloads.start(.parakeet) { try await ParakeetModel.download(chosen, progress: $0) }
                }
                SecondaryButton(title: "I'll add it later", action: onNext)
            }
        }
    }

    private func choose() {
        let store = SettingsStore()
        if store.transcriptionProvider != provider { store.setTranscriptionProvider(provider) }
    }
}

private struct ServiceChoice: View {
    let provider: SettingsStore.TranscriptionProvider
    let selected: Bool
    let action: () -> Void

    var body: some View {
        SelectableCard(selected: selected, idleFill: JotUI.Colors.surface, action: action) {
            HStack(spacing: JotUI.Spacing.xs) {
                IconTile(symbol: provider.symbol, color: provider.tint)
                Text(provider.displayName)
                    .jotFont(.body)
                    .foregroundStyle(JotUI.Colors.onSurface)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if provider.isOnDevice {
                    Text("On this Mac")
                        .jotFont(.labelSmall)
                        .foregroundStyle(JotUI.Colors.success)
                }
            }
            .padding(.horizontal, JotUI.Spacing.s)
            .padding(.vertical, JotUI.Onboarding.choiceVerticalPadding)
        }
        .accessibilityLabel("\(provider.displayName), \(provider.isOnDevice ? "on this Mac" : "cloud")")
    }
}

private struct MicScreen: View {
    let onNext: () -> Void
    let onMakeRoom: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var granted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    @State private var level: Float = 0
    @State private var meter: AudioCaptureEngine?
    @State private var meterGeneration = 0
    @State private var heard = false
    @State private var advancing = false
    @State private var speechFrames = 0
    @State private var inputs: [AudioInputDevices.Device] = []
    @State private var selectedInput: AudioDeviceID?
    @State private var meterTicks = 0
    @State private var deadDevice = false
    @State private var maxLevel: Float = 0
    @State private var settled = false
    @State private var denied = AVCaptureDevice.authorizationStatus(for: .audio) == .denied
    @State private var restricted = AVCaptureDevice.authorizationStatus(for: .audio) == .restricted
    @State private var meterFailure: String?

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
                                .transition(reduceMotion ? AnyTransition.opacity : .scale.combined(with: .opacity))
                        }
                    }
                    .frame(width: 200, height: JotUI.Pill.height)
                    .background(Capsule().fill(JotUI.Colors.surface).shadow(color: .black.opacity(0.15), radius: 10, y: 2))
                    .animation(reduceMotion ? JotMotion.reducedMotion : JotMotion.expressiveDefaultSpatial, value: heard)
                    .onAppear(perform: startMeter)
                    .onDisappear(perform: stopMeter)
                    .task(id: meterGeneration) {
                        guard meterFailure == nil else { return }
                        // Bluetooth mics take 1–2s to negotiate; wait 4s before calling a device dead/quiet.
                        try? await Task.sleep(for: .seconds(4))
                        guard !Task.isCancelled, meterFailure == nil else { return }
                        if meterTicks == 0 { deadDevice = true }
                        settled = true
                        Log.ui.info("mic check on \(currentInputName ?? "?", privacy: .public): \(meterTicks) callbacks, peak \(maxLevel, format: .fixed(precision: 3))")
                    }
                    if let status = micStatus {
                        CaptionText(status.text, isError: status.bad, alignment: .center)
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
                                AudioInputDevices.setDefault(id: newValue)
                                heard = false
                                speechFrames = 0
                                stopMeter()
                                startMeter()
                            }
                        )) {
                            ForEach(inputs) { device in Text(device.name).tag(Optional(device.id)) }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(maxWidth: 260)
                        .jotFont(.labelSmall)
                        CaptionText("Sets your Mac's input device")
                    }
                    SecondaryButton(title: "Continue without speaking") { advance() }
                } else if restricted {
                    Button("Continue without the mic") { advance() }
                        .buttonStyle(.bordered)
                } else {
                    // HIG pre-alert wording: "Continue" leads to the system prompt.
                    PermissionCard(
                        icon: "mic.fill",
                        title: "Microphone",
                        granted: granted,
                        actionTitle: denied ? "Open Settings" : "Continue"
                    ) {
                        if denied {
                            onMakeRoom()
                            AccessibilityTrust.openMicrophoneSettings()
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
                    if denied {
                        Button("Already enabled? Reset microphone permission…") {
                            Task {
                                await AccessibilityTrust.Repair.microphone.perform()
                                checkGrant(bringForward: false)
                                denied = AVCaptureDevice.authorizationStatus(for: .audio) == .denied
                            }
                        }
                        .buttonStyle(.link)
                        .jotFont(.labelSmall)
                    }
                    SecondaryButton(title: "Skip for now") { advance() }
                }
            }
        }
        .onAppear {
            inputs = AudioInputDevices.list()
            selectedInput = AudioInputDevices.currentDefaultID()
        }
        .task(id: granted) {
            guard !granted else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                checkGrant(bringForward: true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            checkGrant(bringForward: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .jotDefaultInputChanged).receive(on: RunLoop.main)) { _ in
            inputs = AudioInputDevices.list()
            selectedInput = AudioInputDevices.currentDefaultID()
        }
        .onChange(of: level) { _, value in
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

    private func checkGrant(bringForward: Bool) {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, !granted else { return }
        micGranted()
        if bringForward { NSApp.activate() }
        granted = true
        denied = false
    }

    private func micGranted() {
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "microphone")
    }

    private func advance(after delay: TimeInterval = 0) {
        guard !advancing else { return }
        advancing = true
        Task { @MainActor in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            stopMeter()
            onNext()
        }
    }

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
        meterGeneration += 1
        let engine = AudioCaptureEngine()
        engine.onLevel = { value in
            Task { @MainActor in
                level = value
                meterTicks += 1
                maxLevel = max(maxLevel, value)
            }
        }
        try? FileManager.default.removeItem(at: Self.micTestScratch)
        do {
            try engine.start(writingTo: Self.micTestScratch)
            meter = engine
        } catch {
            Log.audio.error("onboarding mic check failed to start: \(error.localizedDescription, privacy: .public)")
            meterFailure = error.localizedDescription
        }
    }

    private func stopMeter() {
        if let engine = meter {
            Task.detached(priority: .utility) { _ = await engine.stop() }
        }
        meter = nil
        try? FileManager.default.removeItem(at: Self.micTestScratch)
    }

    static let micTestScratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("onboarding-mic-test.caf")
}

private struct AccessibilityScreen: View {
    let onNext: () -> Void
    let onMakeRoom: () -> Void
    @State private var grant = AccessibilityTrust.grant
    @State private var grantRequested = false
    @State private var slowGrant = false

    private var granted: Bool { grant != .none }

    var body: some View {
        ScreenScaffold("Let it type for you.", "macOS needs your OK before \(AppIdentity.displayName) can place text at your cursor.") {
            VStack(spacing: JotUI.Spacing.m) {
                PermissionCard(
                    icon: "keyboard",
                    title: AccessibilityTrust.paneName,
                    granted: granted,
                    actionTitle: "Grant"
                ) {
                    onMakeRoom()
                    grantRequested = true
                    Task { await AccessibilityTrust.request() }
                }
                if grant == .someApps {
                    CaptionText("Typing is limited to the apps you chose. You can change that list in Privacy & Security.", alignment: .center)
                        .transition(.opacity)
                } else if !granted, let steps = AccessibilityTrust.grantSteps(appName: AppIdentity.displayName) {
                    CaptionText(steps, alignment: .center)
                        .transition(.opacity)
                }
                // Where macOS prompts, the app leaves System Settings closed; a
                // dismissed prompt must not leave the user with no way there.
                if grantRequested, !granted, AccessibilityTrust.promptAppears {
                    Button("Open System Settings") {
                        onMakeRoom()
                        AccessibilityTrust.openSettings()
                    }
                    .buttonStyle(.link)
                    .jotFont(.labelSmall)
                    .transition(.opacity)
                }
                if slowGrant, grant == .none {
                    VStack(spacing: JotUI.Spacing.xxs) {
                        CaptionText("Already switched on? That switch may belong to an earlier copy of \(AppIdentity.displayName).", alignment: .center)
                        Button("Clear it and grant again") {
                            Task { await AccessibilityTrust.Repair.typing.perform() }
                        }
                        .buttonStyle(.link)
                        .jotFont(.labelSmall)
                    }
                    .transition(.opacity)
                }
                PrimaryButton(title: "Continue", disabled: !granted, action: onNext)
                if !granted {
                    SecondaryButton(title: "Set up later", action: onNext)
                        .help("The dictation key stays off until this is granted. You can grant it any time from the menu bar.")
                }
            }
            .animation(JotMotion.defaultEffects, value: grant)
            .animation(JotMotion.defaultEffects, value: grantRequested)
            .animation(JotMotion.defaultEffects, value: slowGrant)
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                recheck(bringForward: true)
            }
        }
        // Counted from the click on Grant, not from screen appear.
        .task(id: grantRequested) {
            guard grantRequested, !slowGrant else { return }
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { slowGrant = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            recheck(bringForward: false)
        }
    }

    private func recheck(bringForward: Bool) {
        let now = AccessibilityTrust.grant
        guard now != grant else { return }
        // Any grant lets the key start; the controller decides.
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "accessibility")
        // A request since macOS 14 (cooperative activation), which the system
        // may refuse while System Settings is in front; the window floats, so
        // it stays in sight either way.
        if now != .none, bringForward { NSApp.activate() }
        grant = now
    }
}

private struct GlobeKeyScreen: View {
    let onNext: () -> Void
    let onMakeRoom: () -> Void
    @State private var fixed = !FnUsageAdvisor.globeKeyConflictsWithFn

    var body: some View {
        ScreenScaffold("Make the 🌐 key yours.", "macOS currently uses the Globe key for its own shortcut. One switch and it's your dictation key.") {
            VStack(spacing: JotUI.Spacing.m) {
                VStack(alignment: .leading, spacing: JotUI.Spacing.xs) {
                    CaptionText("In Keyboard settings, set:")
                    Text("Press 🌐 key to  →  Do Nothing")
                        .jotFont(.title)
                        .foregroundStyle(JotUI.Colors.onSurface)
                }
                .padding(JotUI.Spacing.m)
                .background(RoundedRectangle(cornerRadius: JotUI.Radius.large).fill(JotUI.Colors.surface))

                if fixed {
                    Label("Done — the Globe key is yours", systemImage: "checkmark.circle.fill")
                        .jotFont(.body)
                        .foregroundStyle(JotUI.Colors.success)
                } else {
                    Button("Open Keyboard Settings") {
                        onMakeRoom()
                        FnUsageAdvisor.openKeyboardSettings()
                    }
                    .buttonStyle(.bordered)
                }

                if FnUsageAdvisor.karabinerIsPresent() {
                    CaptionText(
                        "Karabiner-Elements is on this Mac — if fn doesn't respond, add \(AppIdentity.displayName) to its exclusions.",
                        alignment: .center
                    )
                }

                PrimaryButton(title: fixed ? "Continue" : "Skip for now", action: onNext)
            }
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { fixed = !FnUsageAdvisor.globeKeyConflictsWithFn }
            }
        }
    }
}

private struct HowToScreen: View {
    let onNext: () -> Void
    @Bindable private var settings = ObservableSettings.shared
    private var keyName: String { settings.hotkeyKey.displayName }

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
                Picker("Dictation key", selection: $settings.hotkeyKey) {
                    ForEach(HotkeyKey.allCases, id: \.self) { option in
                        Text(option.displayName).tag(option)
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 260)
                CaptionText("No fn or Globe key on your keyboard? Pick another one.")
                PrimaryButton(title: "Got it", action: onNext)
            }
        }
    }

    private func gestureRow(keys: [String], title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: JotUI.Spacing.s) {
            HStack(spacing: JotUI.Spacing.xxs) {
                ForEach(keys, id: \.self, content: keycap)
            }
            .frame(width: 132, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .jotFont(.body)
                    .foregroundStyle(JotUI.Colors.onSurface)
                CaptionText(detail)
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
    let onNext: () -> Void
    let latestRecord: () -> DictationRecord?
    let dictationKeyLive: () -> Bool
    private let settings = ObservableSettings.shared
    private let downloads = ModelDownloads.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var text = ""
    @State private var celebrated = false
    @State private var revealRaw: String?
    @State private var revealClean: String?
    @State private var appearedAt = Date()
    @State private var statusRefresh = 0
    /// The key is started when this screen appears; it gets a moment before a
    /// key that is still off counts as one that cannot start.
    @State private var keyStartSettled = false
    @FocusState private var fieldFocused: Bool

    private var blocker: String? {
        _ = settings.revision
        _ = statusRefresh
        let micAccess: OnboardingPolicy.MicrophoneAccess = switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .authorized
        case .restricted: .restricted
        default: .notGranted
        }
        let store = SettingsStore()
        let downloading = store.transcriptionProvider == .parakeet && downloads.isRunning(.parakeet)
            ? store.parakeetVariant.displayName
            : nil
        return OnboardingPolicy.tryItBlocker(
            accessibility: AccessibilityTrust.grant,
            accessibilityPaneName: AccessibilityTrust.paneName,
            dictationKeyLive: dictationKeyLive() || !keyStartSettled,
            microphoneAccess: micAccess,
            hasTranscriptionService: store.hasTranscriptionKey,
            downloadingModelName: downloading
        )
    }

    private var keyName: String { settings.hotkeyKey.displayName }
    private var hasWords: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        ScreenScaffold("Try it.", "Hold \(keyName) and change your mind mid-sentence:") {
            VStack(spacing: JotUI.Spacing.s) {
                if let blocker {
                    CaptionText(blocker, isError: true, alignment: .center)
                        .frame(maxWidth: 400)
                }
                if revealRaw == nil {
                    Text("“\(OnboardingPolicy.tryItScript)”")
                        .jotFont(.body)
                        .italic()
                        .foregroundStyle(JotUI.Colors.onSurface)
                        .padding(.horizontal, JotUI.Spacing.m)
                        .padding(.vertical, JotUI.Spacing.xs)
                        .background(Capsule().fill(JotUI.Colors.surfaceContainer))
                    CaptionText("(or say anything you like)")
                }
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $text)
                        .focused($fieldFocused)
                        .jotFont(.bodyLarge)
                        .scrollContentBackground(.hidden)
                        .padding(JotUI.Spacing.s)
                        .frame(width: 400, height: 96)
                        .background(RoundedRectangle(cornerRadius: JotUI.Radius.large).fill(JotUI.Colors.surface))
                        .overlay(RoundedRectangle(cornerRadius: JotUI.Radius.large).strokeBorder(JotUI.Colors.outlineVariant.opacity(0.4), lineWidth: 1))
                    if text.isEmpty {
                        Text("Your words will land here.")
                            .jotFont(.bodyLarge)
                            .foregroundStyle(JotUI.Colors.onSurfaceVariant.opacity(0.6))
                            .padding(JotUI.Spacing.m)
                            .allowsHitTesting(false)
                    }
                }
                if let raw = revealRaw, let clean = revealClean {
                    VStack(alignment: .leading, spacing: 3) {
                        revealRow(label: "You said", value: raw, emphasized: false)
                        revealRow(label: "\(AppIdentity.displayName) wrote", value: clean, emphasized: true)
                    }
                    .padding(JotUI.Spacing.s)
                    .frame(width: 400, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: JotUI.Radius.medium).fill(JotUI.Colors.surfaceContainer))
                    .transition(reduceMotion ? AnyTransition.opacity : .move(edge: .bottom).combined(with: .opacity))
                } else if celebrated {
                    let words = text.split(separator: " ").count
                    ConfettiBurst().frame(height: 40)
                    Text("You just dictated \(words) \(words == 1 ? "word" : "words"). That's the whole trick.")
                        .jotFont(.body)
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                }
                if hasWords {
                    PrimaryButton(title: "Continue", action: onNext)
                } else {
                    SecondaryButton(title: "Skip for now", style: .body, action: onNext)
                        .padding(.vertical, JotUI.Spacing.s)
                }
            }
            .animation(reduceMotion ? JotMotion.reducedMotion : JotMotion.expressiveDefaultSpatial, value: revealRaw)
            .animation(reduceMotion ? JotMotion.reducedMotion : JotMotion.expressiveDefaultSpatial, value: celebrated)
        }
        .onChange(of: text) { _, _ in checkLatestRecord() }
        .onReceive(NotificationCenter.default.publisher(for: .gtHistoryDidChange).receive(on: RunLoop.main)) { _ in
            checkLatestRecord()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            statusRefresh += 1
        }
        .onAppear {
            appearedAt = Date()
            fieldFocused = true
            NotificationCenter.default.post(name: .gtSettingDidChange, object: "tryIt")
        }
        // The key and the grants change with no notice to this screen: look
        // again while something is still in the way.
        .task {
            try? await Task.sleep(for: .seconds(2))
            keyStartSettled = true
            while !Task.isCancelled, blocker != nil {
                try? await Task.sleep(for: .seconds(1))
                statusRefresh += 1
            }
        }
    }

    private func revealRow(label: String, value: String, emphasized: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: JotUI.Spacing.xs) {
            Text(label)
                .jotFont(.labelSmall)
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                .frame(width: 62, alignment: .trailing)
            Text(value)
                .jotFont(emphasized ? .body : .labelSmall)
                .italic(!emphasized)
                .foregroundStyle(emphasized ? JotUI.Colors.onSurface : JotUI.Colors.onSurfaceVariant)
                .lineLimit(2)
        }
    }

    private func checkLatestRecord() {
        guard hasWords, revealRaw == nil, let record = latestRecord() else { return }
        switch OnboardingPolicy.tryItOutcome(
            rawTranscript: record.rawTranscript,
            cleanedTranscript: record.cleanedTranscript,
            startedAt: record.startedAt,
            appearedAt: appearedAt
        ) {
        case .none:
            break
        case .celebrated:
            celebrated = true
        case .reveal(let raw, let clean):
            celebrated = true
            revealRaw = raw
            revealClean = clean
        }
    }
}

private struct DoneScreen: View {
    let onFinish: () -> Void
    private let settings = ObservableSettings.shared
    @State private var launchAtLogin = SettingsStore().hasCompletedOnboarding ? LoginItem.isEnabled : true

    var body: some View {
        ScreenScaffold("You're set.", "\(AppIdentity.displayName) lives in your menu bar now. Hold \(settings.hotkeyKey.displayName) anywhere and start talking.") {
            VStack(spacing: JotUI.Spacing.m) {
                Text("It removes filler words like \"umm\" and \"uhh\", follows your change of mind, and takes \"new paragraph\" literally. Teach it your jargon in Settings → Dictionary.")
                    .jotFont(.body)
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 480)
                Toggle("Start \(AppIdentity.displayName) at login", isOn: $launchAtLogin)
                    .toggleStyle(.checkbox)
                PrimaryButton(title: "Start dictating") {
                    do {
                        try LoginItem.setEnabled(launchAtLogin)
                    } catch {
                        // Dev/translocated builds throw routinely — never block finishing onboarding.
                        Log.ui.error("onboarding launch-at-login failed: \(error)")
                    }
                    if launchAtLogin { LoginItem.openSettingsIfApprovalRequired() }
                    onFinish()
                }
            }
        }
    }
}

/// Four-color ballistic confetti — onboarding only (Reduce Motion gets static dots).
private struct ConfettiBurst: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var progress: CGFloat = 0

    private struct Piece {
        let angle: Double
        let reach: CGFloat
        let spin: Double
        let color: Color
        let isBar: Bool
    }

    private static let pieces: [Piece] = (0..<JotUI.Onboarding.confettiCount).map { i in
        let count = Double(JotUI.Onboarding.confettiCount)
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
            HStack(spacing: JotUI.Spacing.xxs) {
                ForEach(0..<4, id: \.self) { i in
                    Circle().fill(JotUI.Colors.brandQuad[i]).frame(width: JotUI.Spacing.xs, height: JotUI.Spacing.xs)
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
                withAnimation(.linear(duration: JotMotion.confettiDuration)) { progress = 1 }
            }
        }
    }

    private struct ConfettiFlight: GeometryEffect {
        let piece: Piece
        var progress: CGFloat

        var animatableData: CGFloat {
            get { progress }
            set { progress = newValue }
        }

        func effectValue(size: CGSize) -> ProjectionTransform {
            let t = progress
            let travel = 1 - (1 - t) * (1 - t)
            let x = cos(piece.angle) * piece.reach * travel
            let rise = -sin(piece.angle) * piece.reach * travel
            let gravity = piece.reach * 0.9 * t * t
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
