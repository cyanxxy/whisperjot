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
import Combine
import ServiceManagement
import SwiftUI
import JotCore

/// The one app window — System Settings idiom: icon-tile sidebar, grouped detail.
/// Your data (History, Dictionary) on top; app configuration below.
@MainActor
final class MainWindowController: NSWindowController {
    private var hosting: NSHostingView<MainView>?
    private let model: MainWindowModel
    private var titleObserver: AnyCancellable?

    init(
        store: HistoryStore?,
        onRetry: @escaping (DictationRecord) -> Void,
        onDeleteAllHistory: @escaping () -> Void
    ) {
        model = MainWindowModel()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 880, height: 580),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = model.selection.title
        window.titlebarAppearsTransparent = true
        window.center()
        super.init(window: window)
        // System Settings idiom: the titlebar names the selected pane (the app
        // name already anchors the sidebar header).
        titleObserver = model.$selection.sink { [weak window] section in
            window?.title = section.title
        }
        window.contentView = NSHostingView(rootView: MainView(
            model: model,
            store: store,
            onRetry: onRetry,
            onDeleteAllHistory: onDeleteAllHistory
        ))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(section: MainSection) {
        model.selection = section
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

enum MainSection: String, CaseIterable, Identifiable {
    case history, dictionary
    case general, dictation, privacy, advanced
    case about
    var id: String { rawValue }

    var title: String {
        switch self {
        case .history: return "History"
        case .dictionary: return "Dictionary"
        case .general: return "General"
        case .dictation: return "Dictation"
        case .privacy: return "Privacy & Storage"
        case .advanced: return "Advanced"
        case .about: return "About"
        }
    }

    var icon: String {
        switch self {
        case .history: return "clock.arrow.circlepath"
        case .dictionary: return "character.book.closed.fill"
        case .general: return "gearshape.fill"
        case .dictation: return "waveform"
        case .privacy: return "hand.raised.fill"
        case .advanced: return "wrench.and.screwdriver.fill"
        case .about: return "info.circle.fill"
        }
    }

    var tileColor: Color {
        switch self {
        case .history: return JotUI.Colors.gBlue
        case .dictionary: return Color(nsColor: .systemOrange)
        case .general: return Color(nsColor: .systemGray)
        case .dictation: return Color(nsColor: .systemTeal)
        case .privacy: return Color(nsColor: .systemGreen)
        case .advanced: return Color(nsColor: .systemIndigo)
        case .about: return Color(nsColor: .systemPink)
        }
    }

    static let dataSections: [MainSection] = [.history, .dictionary]
    static let settingsSections: [MainSection] = [.general, .dictation, .privacy, .advanced, .about]
}

@MainActor
final class MainWindowModel: ObservableObject {
    @Published var selection: MainSection = .history
}

private struct MainView: View {
    @ObservedObject var model: MainWindowModel
    let store: HistoryStore?
    let onRetry: (DictationRecord) -> Void
    let onDeleteAllHistory: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detail
        }
        .frame(minWidth: 880, minHeight: 580)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(AppIdentity.displayName)
                .font(JotUI.TypeScale.title())
                .padding(.horizontal, 14)
                .padding(.top, 20)
                .padding(.bottom, 12)
            ForEach(MainSection.dataSections) { section in
                SidebarRow(section: section, selected: model.selection == section) {
                    model.selection = section
                }
            }
            Text("Settings")
                .font(JotUI.TypeScale.labelSmall())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.top, 16)
                .padding(.bottom, 4)
            ForEach(MainSection.settingsSections) { section in
                SidebarRow(section: section, selected: model.selection == section) {
                    model.selection = section
                }
            }
            Spacer()
        }
        .padding(.horizontal, 8)
        .frame(width: 210)
        .background(.thickMaterial)
    }

    @ViewBuilder
    private var detail: some View {
        Group {
            switch model.selection {
            case .history:
                if let store {
                    HistoryPane(store: store, onRetry: onRetry)
                } else {
                    ContentUnavailableView("History unavailable", systemImage: "clock.badge.exclamationmark")
                }
            case .dictionary:
                DictionaryView()
            case .general:
                GeneralPane().formStyle(.grouped)
            case .dictation:
                DictationPane().formStyle(.grouped)
            case .privacy:
                PrivacyPane(onDeleteAllHistory: onDeleteAllHistory).formStyle(.grouped)
            case .advanced:
                AdvancedPane().formStyle(.grouped)
            case .about:
                AboutPane()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct SidebarRow: View {
    let section: MainSection
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: section.icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(RoundedRectangle(cornerRadius: 6).fill(section.tileColor))
                Text(section.title)
                    .font(JotUI.TypeScale.body())
                    .foregroundStyle(selected ? Color.white : .primary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: JotUI.Radius.small)
                    .fill(selected ? JotUI.Colors.primary
                          : hovering ? Color.primary.opacity(JotUI.StateLayer.hover)
                          : .clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        // The 8% hover layer fades in and out; selection is instant, like
        // System Settings — the click must feel immediate.
        .animation(JotMotion.fastEffects, value: hovering)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - General

struct GeneralPane: View {
    private let settings = SettingsStore()

    @State private var hotkey = SettingsStore().hotkeyKey
    @State private var doubleTapLock = SettingsStore().doubleTapLockEnabled
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        Form {
            Section {
                Picker("Dictation key", selection: $hotkey) {
                    ForEach(HotkeyKey.allCases, id: \.self) { key in
                        Text(key.displayName).tag(key)
                    }
                }
                .onChange(of: hotkey) { _, newKey in
                    settings.setHotkeyKey(newKey)
                }
                Toggle("Double-tap to lock hands-free", isOn: $doubleTapLock)
                    .onChange(of: doubleTapLock) { _, enabled in
                        settings.setDoubleTapLock(enabled)
                    }
            } footer: {
                Text("Hold to talk. Tap Space while holding to go hands-free. Esc cancels.")
            }

            Section {
                Toggle("Start \(AppIdentity.displayName) at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in
                        // The failure-path revert below re-enters onChange with the
                        // inverted value — this guard stops the bounce from calling
                        // into SMAppService a second time.
                        guard enabled != (SMAppService.mainApp.status == .enabled) else { return }
                        do {
                            if enabled {
                                try SMAppService.mainApp.register()
                            } else {
                                try SMAppService.mainApp.unregister()
                            }
                        } catch {
                            Log.ui.error("launch-at-login toggle failed: \(error)")
                            launchAtLogin = SMAppService.mainApp.status == .enabled
                        }
                    }
            }
        }
        // Login-item state lives in macOS, not in our defaults, so it can change
        // with the app running — System Settings › General › Login Items turns it
        // off without telling us. A stale ON toggle is worse than cosmetic here:
        // the onChange guard above compares against the REAL status, so tapping
        // the stale toggle decides nothing changed and silently does nothing.
        // Re-reading on appear also covers reopening the window.
        .onAppear {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            hotkey = settings.hotkeyKey
            doubleTapLock = settings.doubleTapLockEnabled
        }
        // The other panes guard the same way; these two can move under us from
        // the DEBUG jot://set driver.
        .onReceive(NotificationCenter.default.publisher(for: .gtSettingDidChange).receive(on: RunLoop.main)) { note in
            switch note.object as? String {
            case "hotkeyKey": hotkey = settings.hotkeyKey
            case "doubleTapLock": doubleTapLock = settings.doubleTapLockEnabled
            default: break
            }
        }
    }
}

// MARK: - Dictation

struct DictationPane: View {
    private let settings = SettingsStore()
    @State private var sounds = SettingsStore().soundsEnabled
    @State private var smartTranscription = SettingsStore().smartTranscriptionEnabled
    @State private var cleanupPass = SettingsStore().smartCleanupPassEnabled
    @State private var showIdleDot = SettingsStore().showIdleIndicator
    @State private var noiseHandling = SettingsStore().experimentalNoiseHandling
    @State private var liveTranscription = SettingsStore().liveTranscription
    @State private var learnFromEdits = SettingsStore().learnFromEdits
    @State private var provider = SettingsStore().transcriptionProvider

    /// The legacy transport is Gemini-only and has no live socket; other
    /// services stream only where they have an API for it.
    private var liveAvailable: Bool {
        provider.supportsLive && !(provider == .gemini && settings.usesLegacyTranscribeEndpoint)
    }

    var body: some View {
        Form {
            Section {
                Toggle("Sounds", isOn: $sounds)
                    .onChange(of: sounds) { _, enabled in settings.setSoundsEnabled(enabled) }
                Toggle("Show resting indicator", isOn: $showIdleDot)
                    .onChange(of: showIdleDot) { _, show in settings.setShowIdleIndicator(show) }
            } footer: {
                Text("The resting dot grows into a Dictate button on hover; click it for hands-free. Off = the pill appears only while dictating.")
            }

            Section {
                // A service without the mode shows it off, not a greyed-out
                // ON that it would ignore; the user's choice is kept for later.
                Toggle("Smart transcription", isOn: provider.supportsSmart ? $smartTranscription : .constant(false))
                    .onChange(of: smartTranscription) { _, enabled in
                        settings.setSmartTranscription(enabled)
                    }
                    .disabled(!provider.supportsSmart)
            } footer: {
                if !provider.supportsSmart {
                    Text("\(provider.modelName) transcribes word for word — it has no smart mode. Tone matching below still tidies the text if you've added a Gemini key.")
                } else {
                    Text("Removes filler words and applies self-corrections (\"at 2 — actually 3\") as it transcribes. Off = word for word — unless tone matching below is on, which rewrites either way.")
                }
            }

            Section {
                Toggle("Learn words from your edits", isOn: $learnFromEdits)
                    .onChange(of: learnFromEdits) { _, enabled in settings.setLearnFromEdits(enabled) }
            } footer: {
                Text("Fix a name \(AppIdentity.displayName) got wrong and it's added to your Dictionary. \(AppIdentity.displayName) re-reads only the words it just typed, about 10 seconds later — on this Mac, never sent anywhere.")
            }

            Section {
                Toggle("Match tone to the app you're in", isOn: $cleanupPass)
                    .onChange(of: cleanupPass) { _, enabled in
                        guard enabled != settings.smartCleanupPassEnabled else { return }
                        settings.setSmartCleanupPass(enabled)
                    }
                Toggle("Better hearing in loud rooms", isOn: $noiseHandling)
                    .onChange(of: noiseHandling) { _, enabled in
                        settings.setExperimentalNoiseHandling(enabled)
                    }
                Toggle("Live transcription", isOn: liveAvailable ? $liveTranscription : .constant(false))
                    .onChange(of: liveTranscription) { _, enabled in
                        settings.setLiveTranscription(enabled)
                        // Switching it on is an explicit "try again" — clear the
                        // streak that suppressed it, but keep the history so the
                        // footer still tells the truth about how it has gone.
                        if enabled { LiveStats().clearStreak() }
                    }
                    // The legacy transport is a different endpoint entirely, so
                    // live cannot run alongside it. Disabling the control says so;
                    // leaving it tappable but inert is the exact silent no-op this
                    // app keeps writing comments about.
                    .disabled(!liveAvailable)
            } header: {
                Text("Experimental")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if !provider.supportsLive {
                        Text("\(provider.modelName) has no streaming API here, so Live transcription is off while it transcribes.")
                    } else if provider == .gemini, settings.usesLegacyTranscribeEndpoint {
                        Text("Live transcription is unavailable while the legacy transcription endpoint is on in Advanced.")
                    }
                    Text("Tone runs a second model over the transcript so email reads like email and chat like chat — it adds about half a second and sends the transcript text once more. Loud rooms judges your voice against the actual room noise instead of a fixed level. Live streams your voice as you speak instead of uploading at the end — if the connection stumbles it quietly falls back to the normal upload, so nothing is ever lost. All off by default.")
                    if liveAvailable {
                        // Live failing is invisible by design — it just looks like
                        // a slower dictation — so without this the question "is it
                        // actually working?" has no answer.
                        if let summary = LiveStats().summary {
                            Text(summary)
                        }
                        // Paused live still shows its toggle as on; say why
                        // dictations are uploading, and when it tries again.
                        if liveTranscription, let paused = LiveStats().pauseNotice {
                            Text(paused)
                        }
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .gtSettingDidChange).receive(on: RunLoop.main)) { note in
            if note.object as? String == "smartTranscription" {
                smartTranscription = settings.smartTranscriptionEnabled
            }
            if note.object as? String == "transcriptionProvider" {
                provider = settings.transcriptionProvider
            }
            if note.object as? String == "liveTranscription" {
                liveTranscription = settings.liveTranscription
            }
            if note.object as? String == "learnFromEdits" {
                learnFromEdits = settings.learnFromEdits
            }
            // Auto-degrade flips this one off after three gate trips, so a stale
            // ON toggle would make the user's next tap a silent no-op.
            if note.object as? String == "smartCleanupPass" {
                cleanupPass = settings.smartCleanupPassEnabled
            }
            // jot://set drives this headlessly in DEBUG — the pane must not show
            // a stale toggle after the flag moved underneath it.
            if note.object as? String == "experimentalNoiseHandling" {
                noiseHandling = settings.experimentalNoiseHandling
            }
        }
    }
}

// MARK: - Privacy & Storage

struct PrivacyPane: View {
    let onDeleteAllHistory: () -> Void
    private let settings = SettingsStore()
    @State private var retentionDays = SettingsStore().audioRetentionDays
    @State private var confirmingDelete = false

    var body: some View {
        Form {
            Section {
                Picker("Keep audio recordings", selection: $retentionDays) {
                    Text("Never (disables Retry)").tag(-1)
                    Text("24 hours").tag(1)
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                    Text("Forever").tag(0)
                }
                .onChange(of: retentionDays) { _, days in
                    settings.setAudioRetentionDays(days)
                    // Off the main thread — the purge walks every recording folder
                    // and would hitch the pane with a large history (the 6h timer
                    // path already detaches).
                    Task.detached(priority: .utility) {
                        RetentionPolicy(audioRetentionDays: days).purgeExpiredAudio()
                    }
                }
            } footer: {
                Text("Transcripts stay in History until you delete them.")
            }

            Section {
                LabeledContent("Audio") { Text("Sent to the Gemini API with your key") }
                LabeledContent("Transcript text") { Text("Only if tone matching is on — otherwise it never leaves") }
                LabeledContent("Dictionary terms") { Text("Sent with the audio, so names are spelled right as you speak") }
                LabeledContent("Everything else") { Text("Never leaves this Mac") }
            } header: {
                Text("What leaves your Mac")
            } footer: {
                Text("No middleman server, no account, no analytics, no screenshots, no keystroke logging. One network host.")
            }

            Section {
                Button("Delete All History…", role: .destructive) {
                    confirmingDelete = true
                }
                .confirmationDialog(
                    "Delete all dictation history? Audio and transcripts will be removed from this Mac.",
                    isPresented: $confirmingDelete
                ) {
                    Button("Delete Everything", role: .destructive) { onDeleteAllHistory() }
                }
            }
        }
    }
}

// MARK: - Advanced

struct AdvancedPane: View {
    private let settings = SettingsStore()
    /// Placeholders derive from the REAL defaults — a hardcoded string went
    /// stale the day the preview model was retired (dogfood).
    private static let defaultConfig = GeminiConfig()
    @State private var apiKey = ""
    @State private var keyStatus: KeyStatus = KeychainStore.hasAPIKey ? .stored : .missing
    @State private var endpoint = SettingsStore().endpointOverride ?? ""
    @State private var transcribeModel = SettingsStore().transcribeModelOverride ?? ""
    @State private var cleanupModel = SettingsStore().cleanupModelOverride ?? ""

    enum KeyStatus { case missing, stored, validating, valid, invalid, saveFailed, savedOffline }

    private var hasStoredKey: Bool { keyStatus == .stored || keyStatus == .valid || keyStatus == .savedOffline }

    /// Override fields are DRAFTS: they commit on Return, on leaving the field,
    /// or on Apply — and only when valid. Saving every keystroke made
    /// "gemini" or "https://g" live config: queued dictations failed for good
    /// against the half-typed model, and the API key went to the half-typed host.
    private enum OverrideField: Hashable { case endpoint, transcribeModel, cleanupModel }
    @FocusState private var focusedOverride: OverrideField?

    private var endpointProblem: String? { GeminiConfig.endpointOverrideProblem(endpoint) }
    private var transcribeModelProblem: String? { GeminiConfig.modelOverrideProblem(transcribeModel) }
    private var cleanupModelProblem: String? { GeminiConfig.modelOverrideProblem(cleanupModel) }

    private static func normalized(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// What is actually live, so "Not applied yet" re-renders after a commit.
    @State private var appliedEndpoint = SettingsStore().endpointOverride
    @State private var appliedTranscribeModel = SettingsStore().transcribeModelOverride
    @State private var appliedCleanupModel = SettingsStore().cleanupModelOverride

    private var overridesPending: Bool {
        Self.normalized(endpoint) != appliedEndpoint
            || Self.normalized(transcribeModel) != appliedTranscribeModel
            || Self.normalized(cleanupModel) != appliedCleanupModel
    }
    @State private var legacyEndpoint = SettingsStore().usesLegacyTranscribeEndpoint

    var body: some View {
        Form {
            TranscriptionServiceSection()

            Section {
                HStack {
                    SecureField("API key", text: $apiKey,
                                prompt: Text(hasStoredKey ? "••••••••  (stored in Keychain)" : "Paste your key"))
                        .font(JotUI.TypeScale.code)
                    keyStatusBadge
                }
                if keyStatus == .invalid, KeychainStore.hasAPIKey {
                    Text("That key didn't work — your saved key is unchanged.")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(JotUI.Colors.error)
                }
                if keyStatus == .missing, KeychainStore.isSavedKeyUnreadable {
                    Text("This copy of \(AppIdentity.displayName) can't read the key an earlier one saved — paste it again.")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(.secondary)
                }
                if keyStatus == .saveFailed {
                    Text("The key validated but couldn't be saved to your Keychain — try again.")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(JotUI.Colors.error)
                }
                if keyStatus == .savedOffline {
                    Text("You look offline — key saved; it'll be checked on your first dictation.")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("Save & Validate") { saveAndValidate() }
                        .disabled(apiKey.trimmingCharacters(in: .whitespaces).isEmpty)
                    if hasStoredKey {
                        Button("Remove Key…", role: .destructive) { removeKey() }
                    }
                    Spacer()
                    Link("Get a key in Google AI Studio", destination: URL(string: "https://aistudio.google.com/apikey")!)
                        .font(JotUI.TypeScale.labelSmall())
                }
            } header: {
                Text("Gemini API key")
            } footer: {
                Text("Stored in your Mac's Keychain and only ever sent to Google. With another service transcribing, it is used only for tone matching.")
            }

            Section {
                TextField("Endpoint", text: $endpoint,
                          prompt: Text(Self.defaultConfig.endpoint.absoluteString))
                    .font(JotUI.TypeScale.code)
                    .focused($focusedOverride, equals: .endpoint)
                    .onSubmit { applyOverrides() }
                if let endpointProblem {
                    overrideProblemText(endpointProblem, live: Self.normalized(endpoint) == appliedEndpoint)
                }
                TextField("Transcription model", text: $transcribeModel,
                          prompt: Text(Self.defaultConfig.transcribeModel))
                    .font(JotUI.TypeScale.code)
                    .focused($focusedOverride, equals: .transcribeModel)
                    .onSubmit { applyOverrides() }
                if let transcribeModelProblem {
                    overrideProblemText(transcribeModelProblem, live: Self.normalized(transcribeModel) == appliedTranscribeModel)
                }
                TextField("Formatting model", text: $cleanupModel,
                          prompt: Text(Self.defaultConfig.cleanupModel))
                    .font(JotUI.TypeScale.code)
                    .focused($focusedOverride, equals: .cleanupModel)
                    .onSubmit { applyOverrides() }
                if let cleanupModelProblem {
                    overrideProblemText(cleanupModelProblem, live: Self.normalized(cleanupModel) == appliedCleanupModel)
                }
                HStack {
                    if overridesPending {
                        Text("Not applied yet")
                            .font(JotUI.TypeScale.labelSmall())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Apply") { applyOverrides() }
                        .disabled(!overridesPending)
                }
            } header: {
                Text("Model overrides")
            } footer: {
                Text("Preview models get renamed — override here if a model 404s. Leave blank for defaults. Changes take effect when you press Return, leave the field, or click Apply.")
            }
            // Leaving a field commits it, like Return.
            .onChange(of: focusedOverride) { previous, _ in
                if previous != nil { applyOverrides() }
            }

            Section {
                Toggle("Use the previous transcription endpoint", isOn: $legacyEndpoint)
                    .onChange(of: legacyEndpoint) { _, enabled in
                        settings.setLegacyTranscribeEndpoint(enabled)
                    }
            } footer: {
                Text("\(AppIdentity.displayName) transcribes through Gemini's newer interactions endpoint, which is what makes Smart transcription possible. If it starts misbehaving, this switches back to the older one — transcription still works, but it will be word-for-word and Smart transcription will have no effect.")
            }
        }
        // Key saved elsewhere (onboarding, dev-file migration) while this pane is
        // open: refresh the badge — but never clobber in-flight feedback.
        .onReceive(NotificationCenter.default.publisher(for: .gtSettingDidChange).receive(on: RunLoop.main)) { note in
            if note.object as? String == "apiKey", keyStatus == .missing || keyStatus == .stored {
                keyStatus = KeychainStore.hasAPIKey ? .stored : .missing
            }
        }
    }

    @ViewBuilder
    private var keyStatusBadge: some View {
        switch keyStatus {
        case .missing:
            Image(systemName: "key.slash").foregroundStyle(.secondary)
        case .stored, .savedOffline:
            Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
        case .validating:
            ProgressView().controlSize(.small)
        case .valid:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(JotUI.Colors.success)
        case .invalid, .saveFailed:
            Image(systemName: "xmark.circle.fill").foregroundStyle(JotUI.Colors.error)
        }
    }

    private func saveAndValidate() {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        keyStatus = .validating
        Task {
            let client = GeminiClient(apiKey: { key })
            let check = await client.validateKey(endpoint: settings.geminiConfig.endpoint)
            // Same rule as onboarding: a key the server REJECTED never gets
            // saved, but a check we simply could not perform must not wall the
            // user out. The distinction now comes from the response itself
            // instead of a reachability probe that false-negatives.
            switch check {
            case .valid, .unreachable:
                if KeychainStore.saveAPIKey(key) {
                    apiKey = ""
                    keyStatus = check == .valid ? .valid : .savedOffline
                } else {
                    // A green check over a lost key is the worst possible lie.
                    keyStatus = .saveFailed
                }
            case .rejected:
                keyStatus = .invalid
            }
        }
    }

    /// `live`: the flawed value was saved by an older build and is still in use
    /// — "not applied" would be a lie about it.
    private func overrideProblemText(_ problem: String, live: Bool) -> some View {
        Text(live ? "\(problem) — this saved value is still in use; fix or clear it." : "\(problem) — not applied.")
            .font(JotUI.TypeScale.labelSmall())
            .foregroundStyle(JotUI.Colors.error)
    }

    /// Commits each override that changed AND is valid; an invalid draft stays
    /// a draft (its error is on screen) and never becomes live config. Each
    /// commit posts a setting change, which re-drains rows that failed on the
    /// old model/endpoint.
    private func applyOverrides() {
        if endpointProblem == nil, Self.normalized(endpoint) != appliedEndpoint {
            appliedEndpoint = Self.normalized(endpoint)
            settings.setEndpointOverride(appliedEndpoint)
        }
        if transcribeModelProblem == nil, Self.normalized(transcribeModel) != appliedTranscribeModel {
            appliedTranscribeModel = Self.normalized(transcribeModel)
            settings.setTranscribeModelOverride(appliedTranscribeModel)
        }
        if cleanupModelProblem == nil, Self.normalized(cleanupModel) != appliedCleanupModel {
            appliedCleanupModel = Self.normalized(cleanupModel)
            settings.setCleanupModelOverride(appliedCleanupModel)
        }
    }

    private func removeKey() {
        KeychainStore.deleteAPIKey(notify: true)
        apiKey = ""
        keyStatus = .missing
    }
}

/// Which service transcribes, and what it needs: a key (plus the Azure
/// resource for Microsoft), or for the on-device model, the download. The
/// Gemini key keeps its own section: it also carries the tone pass.
struct TranscriptionServiceSection: View {
    typealias Provider = SettingsStore.TranscriptionProvider

    private let settings = SettingsStore()
    @State private var provider = SettingsStore().transcriptionProvider
    @State private var key = ""
    @State private var status: AdvancedPane.KeyStatus = .missing
    @State private var resource = SettingsStore().microsoftResource
    @State private var deployment = SettingsStore().microsoftStreamingDeployment
    @State private var downloadProgress: Double?
    @State private var downloadFailed = false
    @State private var modelInstalled = ParakeetModel.isInstalled
    /// The Azure fields are drafts, like the Gemini overrides: they commit on
    /// Return or on leaving the field, never per keystroke.
    private enum AzureField: Hashable { case resource, deployment }
    @FocusState private var focusedAzureField: AzureField?

    private var hasStoredKey: Bool {
        status == .stored || status == .valid || status == .savedOffline
    }

    var body: some View {
        Section {
            Picker("Transcribe with", selection: $provider) {
                ForEach(Provider.allCases, id: \.self) { option in
                    Text(option.modelName).tag(option)
                }
            }
            .onChange(of: provider) { _, chosen in
                refreshStatus(for: chosen)
                guard chosen != settings.transcriptionProvider else { return }
                settings.setTranscriptionProvider(chosen)
            }
            if provider == .parakeet {
                parakeetRows
            } else if let account = provider.keychainAccount, provider != .gemini {
                if provider == .microsoft { microsoftRows }
                keyRows(account)
            }
        } header: {
            Text("Transcription service")
        } footer: {
            Text(footer)
        }
        .onAppear { refreshStatus(for: provider) }
        .onReceive(NotificationCenter.default.publisher(for: .gtSettingDidChange).receive(on: RunLoop.main)) { note in
            if note.object as? String == "transcriptionProvider" {
                provider = settings.transcriptionProvider
            }
            if note.object as? String == "apiKey" {
                modelInstalled = ParakeetModel.isInstalled
            }
        }
    }

    // MARK: Key

    @ViewBuilder
    private func keyRows(_ account: KeychainStore.Account) -> some View {
        HStack {
            SecureField("\(provider.displayName) key", text: $key,
                        prompt: Text(hasStoredKey ? "••••••••  (stored in Keychain)" : "Paste your \(provider.displayName) API key"))
                .font(JotUI.TypeScale.code)
            statusBadge
        }
        if let note = note(account) {
            Text(note.text)
                .font(JotUI.TypeScale.labelSmall())
                .foregroundStyle(note.isError ? JotUI.Colors.error : .secondary)
        }
        HStack {
            Button("Save & Validate") { saveAndValidate(account) }
                .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty
                          || (provider == .microsoft && Microsoft.resourceNameProblem(resource) != nil))
            if hasStoredKey {
                Button("Remove Key…", role: .destructive) {
                    KeychainStore.deleteAPIKey(account: account, notify: true)
                    key = ""
                    status = .missing
                }
            }
            Spacer()
            if let link = Self.keyPage(provider) {
                Link("Get a key", destination: link)
                    .font(JotUI.TypeScale.labelSmall())
            }
        }
    }

    @ViewBuilder
    private var microsoftRows: some View {
        TextField("Azure resource", text: $resource, prompt: Text("my-speech-resource"))
            .font(JotUI.TypeScale.code)
            .focused($focusedAzureField, equals: .resource)
            .onSubmit { commitMicrosoft() }
        if !resource.isEmpty, let problem = Microsoft.resourceNameProblem(resource) {
            Text(problem)
                .font(JotUI.TypeScale.labelSmall())
                .foregroundStyle(JotUI.Colors.error)
        }
        TextField("Live deployment", text: $deployment, prompt: Text(Microsoft.defaultStreamingDeployment))
            .font(JotUI.TypeScale.code)
            .focused($focusedAzureField, equals: .deployment)
            .onSubmit { commitMicrosoft() }
            .onChange(of: focusedAzureField) { previous, _ in
                if previous != nil { commitMicrosoft() }
            }
            .onDisappear { commitMicrosoft() }
    }

    private func commitMicrosoft() {
        if Microsoft.resourceNameProblem(resource) == nil, resource != settings.microsoftResource {
            settings.setMicrosoftResource(resource)
        }
        if deployment != settings.microsoftStreamingDeployment {
            settings.setMicrosoftStreamingDeployment(deployment)
        }
    }

    private func note(_ account: KeychainStore.Account) -> (text: String, isError: Bool)? {
        switch status {
        case .invalid:
            return KeychainStore.hasKey(account)
                ? ("That key didn't work — your saved key is unchanged.", true)
                : ("\(provider.displayName) didn't accept that key.", true)
        case .saveFailed:
            return ("The key validated but couldn't be saved to your Keychain — try again.", true)
        case .savedOffline:
            return ("You look offline — key saved; it'll be checked on your first dictation.", false)
        case .missing where KeychainStore.isSavedKeyUnreadable(account):
            return ("This copy of \(AppIdentity.displayName) can't read the key an earlier one saved — paste it again.", false)
        default:
            return nil
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch status {
        case .missing:
            Image(systemName: "key.slash").foregroundStyle(.secondary)
        case .stored, .savedOffline:
            Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
        case .validating:
            ProgressView().controlSize(.small)
        case .valid:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(JotUI.Colors.success)
        case .invalid, .saveFailed:
            Image(systemName: "xmark.circle.fill").foregroundStyle(JotUI.Colors.error)
        }
    }

    private func refreshStatus(for provider: Provider) {
        key = ""
        status = provider.keychainAccount.map { KeychainStore.hasKey($0) } == true ? .stored : .missing
    }

    /// Same rule as the Gemini key: a key the server REJECTED is never saved,
    /// but a check that could not be performed must not wall the user out.
    private func saveAndValidate(_ account: KeychainStore.Account) {
        let typed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return }
        commitMicrosoft()
        let chosen = provider
        status = .validating
        Task {
            let check = await ProviderServices.validate(chosen, key: typed, microsoftResource: resource)
            guard chosen == provider else { return }
            switch check {
            case .valid, .unreachable:
                if KeychainStore.saveAPIKey(typed, account: account) {
                    key = ""
                    status = check == .valid ? .valid : .savedOffline
                } else {
                    status = .saveFailed
                }
            case .rejected:
                status = .invalid
            }
        }
    }

    private static func keyPage(_ provider: Provider) -> URL? {
        switch provider {
        case .meta: return URL(string: "https://dev.meta.ai")
        case .microsoft: return URL(string: "https://portal.azure.com")
        case .elevenLabs: return URL(string: "https://elevenlabs.io/app/settings/api-keys")
        case .openAI: return URL(string: "https://platform.openai.com/api-keys")
        case .xai: return URL(string: "https://console.x.ai")
        case .gemini, .parakeet: return nil
        }
    }

    // MARK: On-device model

    @ViewBuilder
    private var parakeetRows: some View {
        HStack {
            if let downloadProgress {
                ProgressView(value: downloadProgress)
                Text(downloadProgress.formatted(.percent.precision(.fractionLength(0))))
                    .font(JotUI.TypeScale.labelSmall())
                    .monospacedDigit()
            } else if modelInstalled {
                Label("Model on this Mac", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(JotUI.Colors.success)
                Spacer()
                Button("Remove Model…", role: .destructive) {
                    ParakeetModel.remove()
                    modelInstalled = false
                }
            } else {
                Button("Download Model (\(ParakeetModel.downloadSize))") { downloadParakeet() }
                Spacer()
            }
        }
        if downloadFailed {
            Text("The download didn't finish — check your connection and try again.")
                .font(JotUI.TypeScale.labelSmall())
                .foregroundStyle(JotUI.Colors.error)
        }
    }

    private func downloadParakeet() {
        downloadFailed = false
        downloadProgress = 0
        Task {
            do {
                try await ParakeetModel.download { fraction in
                    // A late update must not bring back a finished bar.
                    Task { @MainActor in if downloadProgress != nil { downloadProgress = fraction } }
                }
                modelInstalled = ParakeetModel.isInstalled
            } catch {
                downloadFailed = true
            }
            downloadProgress = nil
        }
    }

    // MARK: Footer

    private var footer: String {
        switch provider {
        case .gemini:
            return "Gemini transcribes your recordings. Every other service uses your own key with that company, or for Parakeet, no key and no network at all."
        case .parakeet:
            return "Parakeet runs entirely on this Mac's Neural Engine — after the one-time download from Hugging Face, your recordings never leave it. 25 European languages. Your Dictionary still corrects spellings afterwards, but isn't used while transcribing."
                + Self.sharedNote(provider)
        case .meta:
            return "Recordings go to Meta's Model API (api.meta.ai) under your key and Meta's terms." + Self.sharedNote(provider)
        case .microsoft:
            return "Recordings go to your Azure Speech resource — a Microsoft Foundry resource in centralindia, eastus, northeurope, southeastasia, westus or westus2. Live uses its MAI-Transcribe-2-Streaming deployment (a preview, with no SLA)." + Self.sharedNote(provider)
        case .elevenLabs:
            return "Recordings go to ElevenLabs (api.elevenlabs.io) under your key. Dictionary terms are billed as keyterm prompting (+20%)." + Self.sharedNote(provider)
        case .openAI:
            return "Recordings go to OpenAI (api.openai.com) under your key." + Self.sharedNote(provider)
        case .xai:
            return "Recordings go to xAI (api.x.ai) under your key." + Self.sharedNote(provider)
        }
    }

    private static func sharedNote(_ provider: Provider) -> String {
        var notes: [String] = []
        if !provider.supportsSmart { notes.append("It transcribes word for word: Smart transcription is off.") }
        if !provider.supportsLive { notes.append("Live transcription isn't available.") }
        notes.append("Tone matching still runs through Gemini if you've added a Gemini key.")
        return " " + notes.joined(separator: " ")
    }
}

// MARK: - About

/// Who made this, what version it is, and where to go next. Deliberately a
/// plain page rather than a Form: it is a colophon, not settings.
struct AboutPane: View {
    /// Read from the bundle directly: NSApp.applicationIconImage is set at
    /// launch but the standard About panel ignores it for an LSUIElement app,
    /// which is exactly why this pane exists.
    static let appIcon: NSImage? = Bundle.main
        .url(forResource: "Jot", withExtension: "icns")
        .flatMap(NSImage.init(contentsOf:))

    private var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        return "Version \(short) (\(Bundle.main.buildNumber))"
    }

    var body: some View {
        VStack(spacing: JotUI.Spacing.m) {
            Spacer()
            if let icon = AboutPane.appIcon {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 96, height: 96)
                    .accessibilityHidden(true)
            }
            VStack(spacing: 4) {
                Text(AppIdentity.displayName)
                    .font(JotUI.TypeScale.display())
                    .foregroundStyle(JotUI.Colors.onSurface)
                Text(version)
                    .font(JotUI.TypeScale.body())
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant)
            }
            if let creator = AppIdentity.creator {
                VStack(spacing: 4) {
                    Text("Created by \(creator)")
                        .font(JotUI.TypeScale.body())
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                    // Apache 2.0 derivative: the original stays credited.
                    HStack(spacing: 4) {
                        Text("Based on Jot by")
                            .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                        Link("Ammaar Reshi", destination: JotLinks.author)
                    }
                    .font(JotUI.TypeScale.labelSmall())
                }
            } else {
                HStack(spacing: 4) {
                    Text("Created by")
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                    Link("Ammaar Reshi", destination: JotLinks.author)
                }
                .font(JotUI.TypeScale.body())
            }

            HStack(spacing: JotUI.Spacing.m) {
                Link("Source", destination: JotLinks.repository)
                Link("Privacy", destination: JotLinks.privacy)
                Link("Report a bug", destination: JotLinks.issues)
            }
            .font(JotUI.TypeScale.body())

            Text("Open source under the Apache License 2.0.\nThis is not an officially supported Google product.")
                .font(JotUI.TypeScale.labelSmall())
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                .multilineTextAlignment(.center)
                .padding(.top, JotUI.Spacing.xs)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
