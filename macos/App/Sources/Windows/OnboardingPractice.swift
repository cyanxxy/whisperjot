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

import Accessibility
import AppKit
import AVFoundation
import JotCore
import SwiftUI

// Sources checked 2026-12-30: Apple HIG Onboarding (teach through interactivity,
// brief and optional), Keyboards (Full Keyboard Access) and Accessibility
// (contrast, never color alone); Apple Support kbdm162, Keyboard settings.

// MARK: - Shared pieces

private func announce(_ message: String) {
    AccessibilityNotification.Announcement(message).post()
}

/// A drawn key, printed the way Apple prints it, so it can be matched to the
/// one under the user's finger.
private struct Keycap: View {
    enum Legend: Hashable {
        case dictation(HotkeyKey)
        case space
        case escape
    }

    let legend: Legend
    var scale: CGFloat = 1
    var pressed = false

    var body: some View {
        face
            .padding(JotUI.SetupPractice.keyPadding * scale)
            .frame(width: width * scale, height: JotUI.SetupPractice.keyHeight * scale)
            .background(shape.fill(JotUI.Colors.surface))
            .overlay(shape.strokeBorder(
                pressed ? JotUI.Colors.voice : JotUI.Colors.outline,
                lineWidth: pressed ? JotUI.Settings.selectedCardBorder : JotUI.Settings.cardBorder
            ))
            .offset(y: pressed ? JotUI.SetupPractice.keyDepth : 0)
            .background(shape.fill(JotUI.Colors.outline).offset(y: JotUI.SetupPractice.keyDepth))
            .padding(.bottom, JotUI.SetupPractice.keyDepth)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spokenName)
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: JotUI.Radius.small, style: .continuous)
    }

    @ViewBuilder
    private var face: some View {
        switch legend {
        case .dictation(.fn): modifierFace(symbol: "globe", name: "fn", symbolFirst: false)
        case .dictation(.rightCommand): modifierFace(symbol: "command", name: "command")
        case .dictation(.rightOption): modifierFace(symbol: "option", name: "option")
        case .dictation(.rightControl): modifierFace(symbol: "control", name: "control")
        case .space: keyText("space").frame(maxHeight: .infinity, alignment: .bottom)
        case .escape: keyText("esc").frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        }
    }

    private func modifierFace(symbol: String, name: String, symbolFirst: Bool = true) -> some View {
        let glyph = Image(systemName: symbol)
            .font(.system(size: JotUI.SetupPractice.keyGlyph * scale))
            .foregroundStyle(JotUI.Colors.onSurface)
        return ZStack {
            glyph.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: symbolFirst ? .topLeading : .bottomLeading)
            keyText(name).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: symbolFirst ? .bottomLeading : .topTrailing)
        }
    }

    private func keyText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: JotUI.SetupPractice.keyText * scale, weight: .medium))
            .foregroundStyle(JotUI.Colors.onSurface)
            .fixedSize()
    }

    private var width: CGFloat {
        switch legend {
        case .dictation(.fn), .escape: JotUI.SetupPractice.keyWidth
        case .dictation: JotUI.SetupPractice.modifierKeyWidth
        case .space: JotUI.SetupPractice.spaceKeyWidth
        }
    }

    private var spokenName: String {
        switch legend {
        case .dictation(let key): key.spokenName
        case .space: "Space bar"
        case .escape: "Escape key"
        }
    }
}

private extension HotkeyKey {
    /// `displayName` in words, for VoiceOver and running text.
    var spokenName: String {
        switch self {
        case .fn: "fn (Globe) key"
        case .rightCommand: "right Command key"
        case .rightOption: "right Option key"
        case .rightControl: "right Control key"
        }
    }
}

// MARK: - What dictation still needs

struct SetupSnapshot: Equatable {
    let grant: AccessibilityTrust.Grant
    let keyLive: Bool
    /// Permission is there and the key was just asked to start.
    let keyStarting: Bool
    let microphone: OnboardingPolicy.MicrophoneAccess
    let provider: SettingsStore.TranscriptionProvider
    let serviceReady: Bool
    let serviceChecking: Bool
    let downloadingModel: String?

    /// What is known to be missing. A check still running is not a gap.
    var repair: OnboardingStep? {
        OnboardingPolicy.repairStep(
            accessibility: grant,
            dictationKeyLive: keyLive || keyStarting,
            microphoneAccess: microphone,
            hasTranscriptionService: serviceReady || serviceChecking
        )
    }

    var isChecking: Bool { repair == nil && (keyStarting || serviceChecking) }

    var blocker: String? {
        OnboardingPolicy.tryItBlocker(
            accessibility: grant,
            accessibilityPaneName: AccessibilityTrust.paneName,
            dictationKeyLive: keyLive || keyStarting,
            microphoneAccess: microphone,
            hasTranscriptionService: serviceReady || serviceChecking,
            downloadingModelName: downloadingModel
        )
    }

    /// Nil where setup has nothing to offer: a managed Mac's microphone.
    func repairTitle(for step: OnboardingStep) -> String? {
        switch step {
        case .accessibility: grant == .none ? "Set Up Typing" : "Check Access"
        case .microphone: microphone == .restricted ? nil : "Set Up Mic"
        case .apiKey: downloadingModel == nil ? "Set Up Service" : "View Download"
        default: nil
        }
    }
}

/// Grants and the key's event tap change without telling anyone, so this looks
/// once a second while a screen that reports them is showing.
@MainActor
@Observable
final class SetupWatch {
    private(set) var snapshot: SetupSnapshot?
    /// The key gets a moment to start before being off counts as a fault.
    @ObservationIgnored private var keyStartSettled = false
    /// Nil until macOS has said whether the language's model is on this Mac.
    @ObservationIgnored private var appleSpeechInstalled: Bool?
    @ObservationIgnored private var appleSpeechLanguage: Locale?

    func run(dictationKeyLive: () -> Bool, practice: Bool) async {
        guard !Task.isCancelled else { return }
        if practice { NotificationCenter.default.post(name: .gtSettingDidChange, object: "tryIt") }
        keyStartSettled = false
        let started = ContinuousClock.now
        while !Task.isCancelled {
            keyStartSettled = ContinuousClock.now - started >= .seconds(2)
            refresh(dictationKeyLive: dictationKeyLive)
            if await checkAppleSpeech(), !Task.isCancelled {
                refresh(dictationKeyLive: dictationKeyLive)
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    func refresh(dictationKeyLive: () -> Bool) {
        let now = read(dictationKeyLive: dictationKeyLive)
        if now != snapshot { snapshot = now }
    }

    func read(dictationKeyLive: () -> Bool) -> SetupSnapshot {
        let store = SettingsStore()
        let provider = store.transcriptionProvider
        let grant = AccessibilityTrust.grant
        let microphone: OnboardingPolicy.MicrophoneAccess = switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .authorized
        case .restricted: .restricted
        default: .notGranted
        }
        let keyLive = OnboardingPolicy.canEnableShortcut(
            accessibility: grant, microphoneAuthorized: microphone == .authorized
        ) && dictationKeyLive()
        let usesAppleSpeech = provider == .appleSpeech && AppleSpeech.isAvailable
        let appleSpeechInstalled = appleSpeechLanguage == (store.appleSpeechLocale ?? .current)
            ? self.appleSpeechInstalled : nil
        return SetupSnapshot(
            grant: grant,
            keyLive: keyLive,
            keyStarting: grant != .none && microphone == .authorized && !keyLive && !keyStartSettled,
            microphone: microphone,
            provider: provider,
            serviceReady: store.onboardingProvider != nil && provider.modelProblem == nil
                && store.isProviderReady(provider, appleSpeechReady: appleSpeechInstalled == true),
            serviceChecking: usesAppleSpeech && appleSpeechInstalled == nil,
            downloadingModel: downloadingModel(for: provider, store: store)
        )
    }

    private func downloadingModel(for provider: SettingsStore.TranscriptionProvider, store: SettingsStore) -> String? {
        let downloads = ModelDownloads.shared
        switch provider {
        case .parakeet: return downloads.isRunning(.parakeet) ? store.parakeetVariant.displayName : nil
        case .gguf: return downloads.isRunning(.gguf) ? store.ggufModel?.displayName ?? "your local model" : nil
        case .tinyASR:
            guard let choice = store.tinyASRSelection, downloads.isRunning(.tinyASR(choice.packID)) else { return nil }
            return "TinyASR · \(choice.packID)"
        case .appleSpeech: return downloads.isRunning(.appleSpeech) ? "Apple’s speech model" : nil
        default: return nil
        }
    }

    /// Having the framework is not having the language: macOS fetches that apart.
    private func checkAppleSpeech() async -> Bool {
        let store = SettingsStore()
        guard store.transcriptionProvider == .appleSpeech, AppleSpeech.isAvailable else { return false }
        let requested = store.appleSpeechLocale ?? .current
        if appleSpeechLanguage == requested, appleSpeechInstalled == true { return false }
        let installed = await AppleSpeech.languageReady(for: requested)
        guard !Task.isCancelled, store.transcriptionProvider == .appleSpeech,
              (store.appleSpeechLocale ?? .current) == requested else { return false }
        appleSpeechLanguage = requested
        appleSpeechInstalled = installed
        return true
    }
}

// MARK: - The shortcut

struct HowToScreen: View {
    let onNext: () -> Void
    @Bindable private var settings = ObservableSettings.shared

    var body: some View {
        ScreenScaffold("Hold, speak, let go.", "Your words appear wherever the cursor is. One key does it all.") {
            VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
                SetupCard {
                    VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
                        HoldDemonstration(key: settings.hotkeyKey)
                        Divider()
                        keyPicker
                    }
                }
                SetupCard {
                    VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
                        gestureRow(
                            keys: [.dictation(settings.hotkeyKey), .space], title: "Go hands-free",
                            detail: "While holding, tap Space and let go. Press \(settings.hotkeyKey.displayName) again to finish."
                        )
                        gestureRow(
                            keys: [.escape], title: "Change your mind",
                            detail: "Cancels the dictation. Recordings of 10 seconds or more stay in History."
                        )
                    }
                }
                PrimaryButton(title: "Continue", action: onNext)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var keyPicker: some View {
        VStack(alignment: .leading, spacing: JotUI.Spacing.xxs) {
            HStack {
                Text("Dictation key")
                    .jotFont(.body)
                    .foregroundStyle(JotUI.Colors.onSurface)
                    .accessibilityHidden(true)
                Spacer()
                Picker("Dictation key", selection: $settings.hotkeyKey) {
                    ForEach(HotkeyKey.allCases, id: \.self) { option in
                        Text(option.displayName).tag(option)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: JotUI.SetupPractice.pickerWidth, alignment: .trailing)
            }
            setupCaption("No fn or Globe key on your keyboard? Choose another one.")
        }
    }

    private func gestureRow(keys: [Keycap.Legend], title: String, detail: String) -> some View {
        HStack(alignment: .center, spacing: JotUI.Spacing.m) {
            HStack(spacing: JotUI.Spacing.xs) {
                ForEach(keys, id: \.self) { Keycap(legend: $0) }
            }
            .frame(minWidth: JotUI.SetupPractice.gestureKeysWidth, alignment: .leading)
            VStack(alignment: .leading, spacing: JotUI.Settings.lineGap) {
                Text(title)
                    .jotFont(.body)
                    .foregroundStyle(JotUI.Colors.onSurface)
                setupCaption(detail)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The key goes down, stays down, comes up: a few times, then rests, so nothing
/// keeps moving beside text being read.
private struct HoldDemonstration: View {
    private enum Beat: Int, CaseIterable {
        case hold, speak, release

        var title: String {
            switch self {
            case .hold: "Hold"
            case .speak: "Speak"
            case .release: "Let go"
            }
        }

        var duration: Duration {
            switch self {
            case .hold: JotMotion.Setup.keyHold
            case .speak: JotMotion.Setup.speaking
            case .release: JotMotion.Setup.keyRelease
            }
        }
    }

    private static let repeats = 3

    let key: HotkeyKey
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var beat: Beat?

    var body: some View {
        HStack(spacing: JotUI.Spacing.l) {
            Keycap(
                legend: .dictation(key),
                scale: JotUI.SetupPractice.largeKeyScale,
                pressed: beat == .hold || beat == .speak
            )
            HStack(spacing: JotUI.Spacing.s) {
                ForEach(Beat.allCases, id: \.self, content: step)
            }
        }
        .animation(reduceMotion ? JotMotion.reducedMotion : JotMotion.defaultSpatial, value: beat)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Hold the \(key.spokenName), speak, then let go.")
        .task(id: reduceMotion) {
            beat = nil
            guard !reduceMotion else { return }
            for _ in 0..<Self.repeats {
                for next in Beat.allCases {
                    beat = next
                    do { try await Task.sleep(for: next.duration) } catch { return }
                }
            }
            beat = nil
        }
    }

    private func step(_ step: Beat) -> some View {
        VStack(alignment: .leading, spacing: JotUI.Spacing.xs) {
            Text(step.title)
                .jotFont(.title)
                .foregroundStyle(JotUI.Colors.onSurface)
                .lineLimit(1)
            Capsule()
                .fill(beat == nil || beat == step ? JotUI.Colors.voice : JotUI.Colors.outlineVariant)
                .frame(height: JotUI.SetupPractice.markerHeight)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - The Globe key

struct GlobeKeyScreen: View {
    let onNext: () -> Void
    let onMakeRoom: () -> Void
    @State private var fixed = !FnUsageAdvisor.globeKeyConflictsWithFn

    var body: some View {
        ScreenScaffold(
            fixed ? "The Globe key is free." : "Free up the Globe key.",
            fixed
                ? "macOS no longer has its own action on it, so it’s all yours for dictation."
                : "Optional. macOS runs its own action when you press 🌐, which can get in the way of dictation."
        ) {
            VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
                SetupCard {
                    if fixed {
                        StatusRow(
                            icon: "checkmark.circle.fill", tint: JotUI.Colors.success,
                            title: "“Press 🌐 key to” is set to Do Nothing"
                        ) { EmptyView() }
                    } else {
                        HStack(alignment: .center, spacing: JotUI.Spacing.l) {
                            Keycap(legend: .dictation(.fn), scale: JotUI.SetupPractice.largeKeyScale)
                            VStack(alignment: .leading, spacing: JotUI.Spacing.xs) {
                                direction(1, "Open Keyboard settings.")
                                direction(2, "Set “Press 🌐 key to” to **Do Nothing**. It may say “Press fn key to”.")
                                direction(3, "Come back. This page updates by itself.")
                            }
                        }
                    }
                }
                if FnUsageAdvisor.karabinerIsPresent() {
                    setupCaption("Karabiner-Elements is on this Mac. If fn doesn’t respond, choose another dictation key.")
                }
                if fixed {
                    PrimaryButton(title: "Continue", action: onNext)
                        .keyboardShortcut(.defaultAction)
                } else {
                    HStack(spacing: JotUI.Spacing.m) {
                        PrimaryButton(title: "Open Keyboard Settings") {
                            onMakeRoom()
                            FnUsageAdvisor.openKeyboardSettings()
                        }
                        SecondaryButton(title: "Skip for Now", style: .body, action: onNext)
                    }
                    setupCaption("Prefer another key? Go back and choose one.")
                }
            }
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { fixed = !FnUsageAdvisor.globeKeyConflictsWithFn }
            }
        }
        .onChange(of: fixed) { _, isFixed in
            if isFixed { announce("The Globe key is free for dictation.") }
        }
    }

    private func direction(_ number: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: JotUI.Spacing.xs) {
            Text("\(number).").jotFont(.numeric)
            Text(text)
                .jotFont(.body)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(JotUI.Colors.onSurface)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Try it

struct TryItScreen: View {
    /// Where the practice stands, read from what History says happened.
    private enum Practice: Equatable {
        case waiting
        case trouble(Trouble)
        case landed(Landing)
    }

    private struct Trouble: Equatable {
        let message: String
        var needsService = false
    }

    private struct Landing: Equatable {
        /// What was heard, when cleanup changed it.
        let heard: String?
        let written: String
        let isPartial: Bool

        var wordCount: Int {
            var count = 0
            written.enumerateSubstrings(in: written.startIndex..., options: [.byWords, .substringNotRequired]) { _, _, _, _ in
                count += 1
            }
            return count
        }
    }

    let onNext: () -> Void
    let latestRecord: () -> DictationRecord?
    let dictationKeyLive: () -> Bool
    let onRepair: (OnboardingStep) -> Void
    private let settings = ObservableSettings.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(SetupWatch.self) private var watch
    @State private var text = ""
    @State private var practice = Practice.waiting
    @State private var attemptStartedAt = Date()
    /// A dictation History calls inserted whose words are not in the box yet.
    @State private var unplacedRecord: String?
    @FocusState private var fieldFocused: Bool

    init(
        onNext: @escaping () -> Void,
        latestRecord: @escaping () -> DictationRecord?,
        dictationKeyLive: @escaping () -> Bool,
        onRepair: @escaping (OnboardingStep) -> Void
    ) {
        self.onNext = onNext
        self.latestRecord = latestRecord
        self.dictationKeyLive = dictationKeyLive
        self.onRepair = onRepair
    }

    private var snapshot: SetupSnapshot { watch.snapshot ?? watch.read(dictationKeyLive: dictationKeyLive) }

    private var landing: Landing? {
        if case .landed(let landing) = practice { return landing }
        return nil
    }

    private var isBlocked: Bool { landing == nil && snapshot.repair != nil }

    var body: some View {
        ScreenScaffold(headline, guidance) {
            VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
                if snapshot.isChecking, landing == nil {
                    ProgressView("Checking your setup…").controlSize(.small)
                } else if isBlocked {
                    blockedCard
                } else {
                    if landing == nil { script }
                    field
                    if landing == nil {
                        setupCaption(snapshot.provider.isOnDevice
                            ? "Practice uses \(snapshot.provider.displayName) on this Mac. Your dictation appears in History."
                            : "Practice sends audio to \(snapshot.provider.audioRecipient) and saves the dictation in History.")
                    }
                    result
                }
                actions
            }
            .animation(reduceMotion ? JotMotion.reducedMotion : JotMotion.expressiveDefaultSpatial, value: practice)
            .animation(JotMotion.defaultEffects, value: isBlocked)
        }
        .task(id: unplacedRecord) { await reportIfStillUnplaced() }
        .onChange(of: text) { _, _ in checkLatestRecord() }
        .onChange(of: practice) { _, now in
            switch now {
            case .waiting: break
            case .trouble(let trouble): announce(trouble.message)
            case .landed: announce("Your dictation appeared in the practice box.")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .gtHistoryDidChange).receive(on: RunLoop.main)) { _ in
            checkLatestRecord()
        }
        .onAppear { attemptStartedAt = Date() }
    }

    private var headline: String {
        if landing != nil { return "That’s dictation." }
        return isBlocked ? "One thing first." : "Your turn."
    }

    private var guidance: String {
        if landing != nil {
            return snapshot.grant == .someApps
                ? "Next, try it in an app you allowed in System Settings."
                : "Next, try dictating where you normally type."
        }
        if isBlocked { return "Fix this step to try dictation, or skip practice for now." }
        if snapshot.provider == .tinyASR { return "Hold the key, say a sentence, then let go." }
        return "Hold the key, say the line, then let go."
    }

    private var blockedCard: some View {
        SetupCard {
            StatusRow(
                icon: snapshot.downloadingModel == nil ? "exclamationmark.triangle.fill" : "arrow.down.circle",
                tint: JotUI.Colors.voice,
                title: snapshot.blocker ?? "Dictation isn’t ready yet."
            ) {
                if let step = snapshot.repair, let title = snapshot.repairTitle(for: step) {
                    Button(title) { onRepair(step) }
                        .buttonStyle(.bordered)
                }
            }
        }
    }

    private var practiceLine: String {
        if snapshot.provider.supportsSmart, settings.smartTranscriptionEnabled {
            return OnboardingPolicy.tryItScript
        }
        return "Let’s meet by the station at two."
    }

    private var script: some View {
        SetupCard {
            HStack(alignment: .center, spacing: JotUI.Spacing.m) {
                Keycap(legend: .dictation(settings.hotkeyKey), scale: JotUI.SetupPractice.largeKeyScale)
                VStack(alignment: .leading, spacing: JotUI.Spacing.xxs) {
                    if snapshot.provider == .tinyASR, let choice = settings.tinyASRSelection {
                        setupCaption("Speak in your chosen language")
                        Text(choice.displayName).jotFont(.bodyLarge)
                    } else {
                        setupCaption("Say this, or anything you like")
                        Text("“\(practiceLine)”")
                            .jotFont(.bodyLarge)
                            .foregroundStyle(JotUI.Colors.onSurface)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private var field: some View {
        let shape = RoundedRectangle(cornerRadius: JotUI.Radius.medium, style: .continuous)
        return TextEditor(text: $text)
            .focused($fieldFocused)
            // Focus when the editor actually joins the hierarchy, including
            // after the shortcut or a language download becomes ready.
            .task {
                await Task.yield()
                if !Task.isCancelled { focusField() }
            }
            .jotFont(.bodyLarge)
            .scrollContentBackground(.hidden)
            .padding(JotUI.Spacing.s)
            .frame(maxWidth: .infinity)
            .frame(height: JotUI.SetupPractice.fieldHeight)
            .background(shape.fill(JotUI.Colors.surface))
            .overlay(shape.strokeBorder(
                fieldFocused ? JotUI.Colors.voice : JotUI.Colors.outline,
                lineWidth: fieldFocused ? JotUI.SetupPractice.focusedFieldBorder : JotUI.SetupPractice.fieldBorder
            ))
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(fieldFocused ? "Your words will land here." : "Click here first, then hold the key.")
                        .jotFont(.bodyLarge)
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                        .padding(.horizontal, JotUI.Spacing.m)
                        .padding(.vertical, JotUI.Spacing.s)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityLabel("Practice box")
            .accessibilityHint("Dictated words land here.")
    }

    @ViewBuilder
    private var result: some View {
        switch practice {
        case .waiting:
            EmptyView()
        case .trouble(let trouble):
            StatusRow(icon: "info.circle.fill", tint: JotUI.Colors.voice, title: trouble.message) {
                if trouble.needsService {
                    Button("Check Service") { onRepair(.apiKey) }
                        .buttonStyle(.bordered)
                }
            }
        case .landed(let landing):
            receipt(landing)
                .transition(reduceMotion ? AnyTransition.opacity : .move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func receipt(_ landing: Landing) -> some View {
        let count = landing.wordCount
        return SetupCard {
            VStack(alignment: .leading, spacing: JotUI.Spacing.s) {
                StatusRow(
                    icon: "checkmark.circle.fill", tint: JotUI.Colors.success,
                    title: "\(count) \(count == 1 ? "word" : "words"), typed by your voice",
                    detail: landing.isPartial ? "Some words may be missing. Try again to compare." : nil
                ) { EmptyView() }
                if let heard = landing.heard {
                    Divider()
                    comparison(label: "Heard", value: heard, emphasized: false)
                    comparison(label: "Typed", value: landing.written, emphasized: true)
                }
            }
        }
        // Reduce Motion's still dots sit clear of the words.
        .overlay(alignment: reduceMotion ? .topTrailing : .top) {
            ConfettiBurst()
                .frame(height: JotUI.SetupPractice.confettiHeight)
                .padding(.horizontal, JotUI.Spacing.m)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func comparison(label: String, value: String, emphasized: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: JotUI.Spacing.xs) {
            Text(label)
                .jotFont(.labelSmall)
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                .frame(width: JotUI.SetupPractice.comparisonLabelWidth, alignment: .leading)
            Text(value)
                .jotFont(.body)
                .foregroundStyle(emphasized ? JotUI.Colors.onSurface : JotUI.Colors.onSurfaceVariant)
                .lineLimit(2)
        }
        .accessibilityElement(children: .combine)
    }

    // No Return shortcut here: Return belongs to the box, and the user may have
    // dictation press it after each insert.
    private var actions: some View {
        HStack(spacing: JotUI.Spacing.m) {
            if landing != nil {
                PrimaryButton(title: "Continue", action: onNext)
                SecondaryButton(title: "Try Again", style: .body, action: tryAgain)
            } else {
                SecondaryButton(title: "Skip Practice", style: .body, action: onNext)
                if case .trouble = practice, !isBlocked {
                    SecondaryButton(title: "Try Again", style: .body, action: tryAgain)
                }
            }
        }
    }

    private func focusField() {
        fieldFocused = true
    }

    private func tryAgain() {
        attemptStartedAt = Date()
        unplacedRecord = nil
        practice = .waiting
        text = ""
        focusField()
    }

    private func checkLatestRecord() {
        guard landing == nil, let record = latestRecord(), record.startedAt >= attemptStartedAt,
              record.targetAppBundleID == Bundle.main.bundleIdentifier else { return }
        switch SessionMeta.Status(rawValue: record.status) {
        case .inserted:
            if let landed = landing(from: record) {
                unplacedRecord = nil
                practice = .landed(landed)
            } else {
                // ⌘V can reach the box after History has its row.
                unplacedRecord = record.id
            }
        case .copiedToClipboard:
            practice = .trouble(Trouble(message: "Your words are on the clipboard. Click in the box and press ⌘V, or try again."))
        case .awaitingChip, .recovered:
            practice = .trouble(Trouble(message: "Your words are safe in History, but they couldn’t be typed here."))
        case .heldSecure:
            practice = .trouble(Trouble(message: "macOS is protecting a password field, so nothing was typed. Your words are in History."))
        case .queuedForRetry:
            practice = .trouble(Trouble(message: record.errorCode == "offline"
                ? "You’re offline. The recording is saved and will be transcribed when you’re back."
                : "The recording is saved and will be transcribed later."))
        case .failed:
            practice = .trouble(failure(record.errorCode))
        case .cancelled:
            practice = .trouble(Trouble(message: "Cancelled. The recording is in History."))
        case .recording, .recorded, .transcribing, .silent, .none:
            break
        }
    }

    /// Success is a finished dictation whose words are in this box. Typed text,
    /// or a dictation that went to another app, is neither.
    private func landing(from record: DictationRecord) -> Landing? {
        guard let written = record.cleanedTranscript,
              OnboardingPolicy.practiceMatches(target: record.targetAppBundleID, appID: Bundle.main.bundleIdentifier,
                                              transcript: written, field: text) else { return nil }
        switch OnboardingPolicy.tryItOutcome(
            rawTranscript: record.rawTranscript,
            cleanedTranscript: written,
            startedAt: record.startedAt,
            appearedAt: attemptStartedAt
        ) {
        case .none: return nil
        case .celebrated: return Landing(heard: nil, written: written, isPartial: record.isPartial)
        case .reveal(let raw, let clean): return Landing(heard: raw, written: clean, isPartial: record.isPartial)
        }
    }

    private func failure(_ code: String?) -> Trouble {
        switch code {
        case "tooNoisy", "empty":
            Trouble(message: "No clear speech came through. Move closer to the microphone and try again.")
        case "auth", "model", "quota", "local_model":
            Trouble(message: "Your transcription service couldn’t do that one. The recording is in History.", needsService: true)
        default:
            Trouble(message: "That one didn’t get transcribed. The recording is in History. Try again.")
        }
    }

    private func reportIfStillUnplaced() async {
        guard let id = unplacedRecord else { return }
        do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
        guard !Task.isCancelled, landing == nil, unplacedRecord == id, latestRecord()?.id == id else { return }
        practice = .trouble(Trouble(message: "Your words didn’t land in this box. Click in it, then try again. They’re also in History."))
    }
}

// MARK: - Done

struct DoneScreen: View {
    private enum Verdict {
        case ready, checking, downloading, microphoneRestricted
        case missing(OnboardingStep)
    }

    let onFinish: () -> Void
    let dictationKeyLive: () -> Bool
    let onRepair: (OnboardingStep) -> Void
    private let settings = ObservableSettings.shared
    @Environment(SetupWatch.self) private var watch
    // An untouched checkbox follows System Settings and must not overwrite
    // a newer choice when the user eventually finishes setup.
    @Binding var launchAtLogin: Bool?
    private let login = LoginItem.shared

    private var startAtLogin: Binding<Bool> {
        Binding(get: { launchAtLogin ?? login.isRegistered }, set: {
            launchAtLogin = $0 == login.isRegistered ? nil : $0
            loginFailure = false
        })
    }

    @State private var loginFailure = false
    private var snapshot: SetupSnapshot { watch.snapshot ?? watch.read(dictationKeyLive: dictationKeyLive) }

    private var verdict: Verdict {
        let now = snapshot
        if now.isChecking { return .checking }
        guard let step = now.repair else { return .ready }
        if step == .microphone, now.microphone == .restricted { return .microphoneRestricted }
        if step == .apiKey, now.downloadingModel != nil { return .downloading }
        return .missing(step)
    }

    var body: some View {
        ScreenScaffold(headline, guidance) {
            VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
                SetupCard {
                    VStack(alignment: .leading, spacing: JotUI.Spacing.s) {
                        typingRow
                        Divider()
                        keyRow
                        Divider()
                        microphoneRow
                        Divider()
                        serviceRow
                    }
                }
                VStack(alignment: .leading, spacing: JotUI.Spacing.xxs) {
                    Toggle("Start \(AppIdentity.displayName) at login", isOn: startAtLogin)
                        .toggleStyle(.checkbox)
                        .jotFont(.body)
                    if loginFailure {
                        setupCaption("macOS couldn’t change this setting. You can try again in Settings → General.", isError: true)
                    } else if startAtLogin.wrappedValue, login.requiresApproval {
                        HStack(spacing: JotUI.Spacing.s) {
                            setupCaption("Waiting for macOS approval.")
                            Button("Open Login Items…") { login.openSettingsIfApprovalRequired() }
                        }
                    }
                }
                actions
            }
        }
        .onAppear { login.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            login.refresh()
        }
    }

    private var headline: String {
        switch verdict {
        case .ready: "Your setup is complete."
        case .checking: "Checking your setup."
        case .downloading, .missing: "Almost there."
        case .microphoneRestricted: "The microphone is blocked."
        }
    }

    private var guidance: String {
        switch verdict {
        case .ready:
            snapshot.grant == .someApps
                ? "Hold \(settings.hotkeyKey.displayName) in the apps you chose and start talking. \(AppIdentity.displayName) lives in the menu bar."
                : "Hold \(settings.hotkeyKey.displayName) wherever you type and start talking. \(AppIdentity.displayName) lives in the menu bar."
        case .checking: "This takes a moment."
        case .downloading: "You can finish now. Dictation works once the download is done."
        case .microphoneRestricted: "A managed setting on this Mac blocks it. Dictation can’t hear you until that changes."
        case .missing: "Finish the steps below, or come back from Run Setup in the menu bar."
        }
    }

    private var typingRow: some View {
        let allowed = snapshot.grant != .none
        let detail = switch snapshot.grant {
        case .none: "Needs \(AccessibilityTrust.paneName)"
        case .someApps: "Allowed in the apps you chose"
        case .allApps: "Allowed"
        }
        return row("Typing at your cursor", detail: detail, ready: allowed, fix: .accessibility)
    }

    private var keyRow: some View {
        let detail = if snapshot.keyLive {
            "Hold \(settings.hotkeyKey.displayName) to talk"
        } else if snapshot.keyStarting {
            "Starting…"
        } else if snapshot.grant == .none {
            "Off until typing is allowed"
        } else if snapshot.microphone != .authorized {
            "Waiting for microphone access"
        } else {
            "The shortcut hasn’t started. Check access and try again."
        }
        return row(
            "Dictation key", detail: detail, ready: snapshot.keyLive, checking: snapshot.keyStarting,
            fix: snapshot.grant == .none || snapshot.microphone != .authorized ? nil : .accessibility
        )
    }

    private var microphoneRow: some View {
        let detail = switch snapshot.microphone {
        case .authorized: "Allowed"
        case .notGranted: "Not allowed yet"
        case .restricted: "Blocked by a managed setting"
        }
        return row("Microphone", detail: detail, ready: snapshot.microphone == .authorized, fix: .microphone)
    }

    private var serviceRow: some View {
        let provider = snapshot.provider
        let detail = if snapshot.serviceReady {
            // A saved key is all this knows; only a dictation proves it works.
            provider.isOnDevice
                ? "Transcribes on this Mac"
                : "Sends your recordings to \(provider.audioRecipient) with your saved key"
        } else if snapshot.serviceChecking {
            "Checking…"
        } else if let model = snapshot.downloadingModel {
            "Downloading \(model)…"
        } else if let problem = provider.modelProblem {
            problem
        } else {
            "Not set up yet"
        }
        return row(
            settings.chosenProvider == nil ? "Transcription" : "Transcription: \(provider.displayName)", detail: detail,
            ready: snapshot.serviceReady, checking: snapshot.serviceChecking, fix: .apiKey
        )
    }

    private func row(
        _ title: String, detail: String, ready: Bool, checking: Bool = false, fix: OnboardingStep?
    ) -> some View {
        let savedKey = ready && fix == .apiKey && !snapshot.provider.isOnDevice
        let readyIcon = savedKey ? "key" : "checkmark.circle.fill"
        let readyTint = savedKey ? JotUI.Colors.onSurfaceVariant : JotUI.Colors.success
        return StatusRow(
            icon: ready ? readyIcon : checking ? "ellipsis.circle" : "exclamationmark.circle.fill",
            tint: ready ? readyTint : checking ? JotUI.Colors.onSurfaceVariant : JotUI.Colors.voice,
            title: title,
            detail: detail
        ) {
            if !ready, !checking, let fix, let action = snapshot.repairTitle(for: fix) {
                Button(action) { onRepair(fix) }
                    .buttonStyle(.bordered)
            }
        }
    }

    private var actions: some View {
        HStack(spacing: JotUI.Spacing.m) {
            switch verdict {
            case .ready:
                PrimaryButton(title: "Done", action: finish)
                    .keyboardShortcut(.defaultAction)
            case .checking:
                PrimaryButton(title: "Checking…", disabled: true, action: {})
            case .downloading, .microphoneRestricted:
                PrimaryButton(title: "Finish", action: finish)
                    .keyboardShortcut(.defaultAction)
            case .missing(let step):
                PrimaryButton(title: snapshot.repairTitle(for: step) ?? "Review Setup") { onRepair(step) }
                    .keyboardShortcut(.defaultAction)
                SecondaryButton(title: "Do This Later", style: .body, action: finish)
            }
        }
    }

    private func finish() {
        do {
            if let launchAtLogin { try login.setEnabled(launchAtLogin) }
        } catch {
            Log.ui.error("onboarding launch-at-login failed: \(error)")
            launchAtLogin = nil
            loginFailure = true
            return
        }
        if launchAtLogin == true { login.openSettingsIfApprovalRequired() }
        onFinish()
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
