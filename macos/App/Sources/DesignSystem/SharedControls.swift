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
import Observation
import ServiceManagement
import SwiftUI

/// Single main-actor observable mirror of `SettingsStore` and Keychain presence.
/// Subscribes to `.gtSettingDidChange` once, replacing per-view `@State` copies,
/// `.onChange` syncs, and `.onReceive` switches across Settings and History.
@MainActor
@Observable
final class ObservableSettings {
    static let shared = ObservableSettings()

    @ObservationIgnored private let store = SettingsStore()
    @ObservationIgnored private var observer: NSObjectProtocol?
    private(set) var revision = 0

    private init() {
        observer = NotificationCenter.default.addObserver(
            forName: .gtSettingDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.revision += 1 }
        }
    }

    private func read<T>(_ keyPath: KeyPath<SettingsStore, T>) -> T {
        _ = revision
        return store[keyPath: keyPath]
    }

    var hotkeyKey: HotkeyKey {
        get { read(\.hotkeyKey) }
        set { if newValue != store.hotkeyKey { store.setHotkeyKey(newValue) } }
    }

    var doubleTapLockEnabled: Bool {
        get { read(\.doubleTapLockEnabled) }
        set { if newValue != store.doubleTapLockEnabled { store.setDoubleTapLock(newValue) } }
    }

    var soundsEnabled: Bool {
        get { read(\.soundsEnabled) }
        set { if newValue != store.soundsEnabled { store.setSoundsEnabled(newValue) } }
    }

    var showIdleIndicator: Bool {
        get { read(\.showIdleIndicator) }
        set { if newValue != store.showIdleIndicator { store.setShowIdleIndicator(newValue) } }
    }

    var smartTranscriptionEnabled: Bool {
        get { read(\.smartTranscriptionEnabled) }
        set { if newValue != store.smartTranscriptionEnabled { store.setSmartTranscription(newValue) } }
    }

    var speechGate: Bool {
        get { read(\.speechGate) }
        set { if newValue != store.speechGate { store.setSpeechGate(newValue) } }
    }

    var learnFromEdits: Bool {
        get { read(\.learnFromEdits) }
        set { if newValue != store.learnFromEdits { store.setLearnFromEdits(newValue) } }
    }

    var useScreenContext: Bool {
        get { read(\.useScreenContext) }
        set { if newValue != store.useScreenContext { store.setUseScreenContext(newValue) } }
    }

    var experimentalNoiseHandling: Bool {
        get { read(\.experimentalNoiseHandling) }
        set { if newValue != store.experimentalNoiseHandling { store.setExperimentalNoiseHandling(newValue) } }
    }

    var pasteWaitsForRead: Bool {
        get { read(\.pasteWaitsForRead) }
        set { if newValue != store.pasteWaitsForRead { store.setPasteWaitsForRead(newValue) } }
    }

    var submitsAfterInsert: Bool {
        get { read(\.submitsAfterInsert) }
        set { if newValue != store.submitsAfterInsert { store.setSubmitsAfterInsert(newValue) } }
    }

    var liveTranscription: Bool {
        get { read(\.liveTranscription) }
        set {
            guard newValue != store.liveTranscription else { return }
            store.setLiveTranscription(newValue)
            // Switching it on is an explicit "try again" — clear the failure streak.
            if newValue { LiveStats(provider: store.transcriptionProvider).clearStreak() }
        }
    }

    var audioRetentionDays: Int {
        get { read(\.audioRetentionDays) }
        set {
            guard newValue != store.audioRetentionDays else { return }
            store.setAudioRetentionDays(newValue)
            Task.detached(priority: .utility) {
                RetentionPolicy().purgeExpiredAudio()
            }
        }
    }

    var chosenProvider: SettingsStore.TranscriptionProvider? { read(\.onboardingProvider) }
    var selectedProvider: SettingsStore.TranscriptionProvider? { read(\.selectedProvider) }

    var transcriptionProvider: SettingsStore.TranscriptionProvider { read(\.transcriptionProvider) }
    var tinyASRSelection: TinyASRSelection? { read(\.tinyASRSelection) }
    var geminiConfig: GeminiConfig { read(\.geminiConfig) }

    var openRouterModel: String {
        get { modelName(for: .openRouter) }
        set {
            guard newValue != OpenRouter.model, SettingsStore.modelOverrideProblem(newValue, for: .openRouter) == nil else { return }
            store.setModelOverride(newValue == OpenRouter.defaultModel ? nil : newValue, for: .openRouter)
        }
    }

    /// Settings and setup must both stage the exact choice before activating
    /// TinyASR. Never acknowledge a partial preference change.
    func selectProvider(_ provider: SettingsStore.TranscriptionProvider, tinyASR: TinyASRSelection?) -> Bool {
        if provider == .tinyASR {
            guard let tinyASR else { return false }
            if store.tinyASRSelection != tinyASR {
                store.setTinyASRSelection(tinyASR)
                guard store.tinyASRSelection == tinyASR else { return false }
            }
        }
        if provider != store.onboardingProvider { store.setTranscriptionProvider(provider) }
        return store.onboardingProvider == provider && (provider != .tinyASR || store.tinyASRSelection == tinyASR)
    }

    var spokenLanguages: SpokenLanguages {
        get { read(\.spokenLanguages) }
        set { if newValue != store.spokenLanguages { store.setSpokenLanguages(newValue) } }
    }

    var parakeetVariant: ParakeetVariant {
        get { read(\.parakeetVariant) }
        set { if newValue != store.parakeetVariant { store.setParakeetVariant(newValue) } }
    }

    var parakeetVocabularyBoosting: Bool {
        get { read(\.parakeetVocabularyBoosting) }
        set { if newValue != store.parakeetVocabularyBoosting { store.setParakeetVocabularyBoosting(newValue) } }
    }

    var unloadLocalModelWhenIdle: Bool {
        get { read(\.unloadLocalModelWhenIdle) }
        set { if newValue != store.unloadLocalModelWhenIdle { store.setUnloadLocalModelWhenIdle(newValue) } }
    }

    var localModelIdleMinutes: Int {
        get { read(\.localModelIdleMinutes) }
        set { if newValue != store.localModelIdleMinutes { store.setLocalModelIdleMinutes(newValue) } }
    }

    var ggufModelID: String? {
        get { read(\.ggufModel)?.id }
        set { if newValue != store.ggufModel?.id { store.setGGUFModel(newValue) } }
    }

    func hasKey(_ account: KeychainStore.Account) -> Bool {
        _ = revision
        return KeychainStore.hasKey(account)
    }

    func isProviderReady(
        _ provider: SettingsStore.TranscriptionProvider,
        appleSpeechReady: Bool = AppleSpeech.isAvailable
    ) -> Bool {
        _ = revision
        return store.isProviderReady(provider, appleSpeechReady: appleSpeechReady)
    }

    func modelName(for provider: SettingsStore.TranscriptionProvider) -> String {
        _ = revision
        return provider.modelName
    }
}

/// Shared launch-at-login wrapper for General Settings and Onboarding.
@MainActor
@Observable
final class LoginItem {
    static let shared = LoginItem()
    private var status = SMAppService.mainApp.status

    private init() {}

    // Apple SMAppService.Status.requiresApproval, checked 2026-12-30.
    // Pending items are registered and must still be removable.
    var isRegistered: Bool { status == .enabled || requiresApproval }
    var requiresApproval: Bool { status == .requiresApproval }

    func refresh() { status = SMAppService.mainApp.status }

    func setEnabled(_ enabled: Bool) throws {
        refresh()
        guard enabled != isRegistered else { return }
        defer { refresh() }
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    func openSettingsIfApprovalRequired() {
        refresh()
        if requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }
}

/// Multiline caption / error line used across Settings and Onboarding.
struct CaptionText: View {
    let text: String
    var isError = false
    var alignment: TextAlignment = .leading

    let style: JotTextStyle

    init(_ text: String, isError: Bool = false, alignment: TextAlignment = .leading, style: JotTextStyle = .labelSmall) {
        self.text = text
        self.style = style
        self.isError = isError
        self.alignment = alignment
    }

    var body: some View {
        Text(text)
            .jotFont(style)
            .foregroundStyle(isError ? JotUI.Colors.error : JotUI.Colors.onSurfaceVariant)
            .multilineTextAlignment(alignment)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Hoverable, selectable rounded card shared by Settings service cards and Onboarding choices.
struct SelectableCard<Content: View>: View {
    let selected: Bool
    var idleFill: Color = .clear
    let action: () -> Void
    @ViewBuilder let content: Content
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            content
                .contentShape(RoundedRectangle(cornerRadius: JotUI.Radius.medium, style: .continuous))
                .background(
                    RoundedRectangle(cornerRadius: JotUI.Radius.medium, style: .continuous)
                        .fill(selected ? JotUI.Colors.voice.opacity(JotUI.SetupService.selectedTint)
                              : hovering ? Color.primary.opacity(JotUI.StateLayer.hover)
                              : idleFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: JotUI.Radius.medium, style: .continuous)
                        .strokeBorder(
                            selected ? JotUI.Colors.voice : JotUI.Colors.outlineVariant,
                            lineWidth: selected ? JotUI.Settings.selectedCardBorder : JotUI.Settings.cardBorder
                        )
                )
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(JotMotion.fastEffects, value: hovering)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

struct PressableButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && isEnabled
        configuration.label
            .scaleEffect(pressed && !reduceMotion ? JotMotion.Press.scale : 1)
            .opacity(pressed && reduceMotion ? JotUI.StateLayer.pressed : 1)
            .animation(reduceMotion ? JotMotion.reducedMotion : JotMotion.fastSpatial, value: pressed)
    }
}

/// The same selection, type and keyboard focus treatment in setup and Settings.
struct SidebarButton: View {
    let title: String
    let symbol: String
    let glyphColor: Color
    let selected: Bool
    var unavailable = false
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: JotUI.Spacing.xs) {
                Image(systemName: symbol)
                    .font(.system(size: JotUI.Onboarding.railGlyph, weight: .medium))
                    .foregroundStyle(glyphColor)
                    .frame(width: JotUI.Onboarding.railGlyphWidth)
                Text(title)
                    .jotFont(.body)
                    .foregroundStyle(unavailable ? JotUI.Colors.onSurfaceVariant : JotUI.Colors.onSurface)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, JotUI.Spacing.xs)
            .frame(height: JotUI.Onboarding.railRowHeight)
            .background(RoundedRectangle(cornerRadius: JotUI.Radius.small, style: .continuous).fill(fill))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(unavailable)
        .onHover { hovering = $0 }
        .animation(reduceMotion ? JotMotion.reducedMotion : JotMotion.fastEffects, value: hovering)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var fill: Color {
        if selected { return JotUI.Colors.voice.opacity(JotUI.Onboarding.currentRowWash) }
        return hovering && !unavailable ? Color.primary.opacity(JotUI.StateLayer.hover) : .clear
    }
}

/// An icon, a line and an optional way to act on it. The icon's shape carries
/// the state, so color is never the only signal.
struct StatusRow<Trailing: View>: View {
    let icon: String
    let tint: Color
    let title: String
    var detail: String?
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: JotUI.Spacing.s) {
            HStack(alignment: .center, spacing: JotUI.Spacing.s) {
                Image(systemName: icon)
                    .font(.system(size: JotUI.SetupPractice.statusGlyph, weight: .medium))
                    .foregroundStyle(tint)
                    .frame(width: JotUI.SetupPractice.statusWidth)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: JotUI.Settings.lineGap) {
                    Text(title)
                        .jotFont(.body)
                        .foregroundStyle(JotUI.Colors.onSurface)
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail { setupCaption(detail) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
            trailing
        }
    }
}
