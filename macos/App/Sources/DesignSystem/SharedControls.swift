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

    var smartCleanupPassEnabled: Bool {
        get { read(\.smartCleanupPassEnabled) }
        set { if newValue != store.smartCleanupPassEnabled { store.setSmartCleanupPass(newValue) } }
    }

    var toneModel: SettingsStore.ToneModel {
        get { read(\.toneModel) }
        set { if newValue != store.toneModel { store.setToneModel(newValue) } }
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

    var usesLegacyTranscribeEndpoint: Bool {
        get { read(\.usesLegacyTranscribeEndpoint) }
        set { if newValue != store.usesLegacyTranscribeEndpoint { store.setLegacyTranscribeEndpoint(newValue) } }
    }

    var audioRetentionDays: Int {
        get { read(\.audioRetentionDays) }
        set {
            guard newValue != store.audioRetentionDays else { return }
            store.setAudioRetentionDays(newValue)
            Task.detached(priority: .utility) {
                RetentionPolicy(audioRetentionDays: newValue).purgeExpiredAudio()
            }
        }
    }

    var transcriptionProvider: SettingsStore.TranscriptionProvider {
        get { read(\.transcriptionProvider) }
        set { if newValue != store.transcriptionProvider { store.setTranscriptionProvider(newValue) } }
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

    var hasGeminiKey: Bool {
        _ = revision
        return KeychainStore.hasAPIKey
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
enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }
    static var requiresApproval: Bool { SMAppService.mainApp.status == .requiresApproval }

    static func setEnabled(_ enabled: Bool) throws {
        guard enabled != isEnabled else { return }
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    @MainActor
    static func openSettingsIfApprovalRequired() {
        if requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
    }
}

/// Multiline caption / error line used across Settings and Onboarding.
struct CaptionText: View {
    let text: String
    var isError = false
    var alignment: TextAlignment = .leading

    init(_ text: String, isError: Bool = false, alignment: TextAlignment = .leading) {
        self.text = text
        self.isError = isError
        self.alignment = alignment
    }

    var body: some View {
        Text(text)
            .jotFont(.labelSmall)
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
                        .fill(selected ? JotUI.Colors.primaryContainer.opacity(JotUI.Settings.selectedCardTint)
                              : hovering ? Color.primary.opacity(JotUI.StateLayer.hover)
                              : idleFill)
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
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}
