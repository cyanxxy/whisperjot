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
import JotCore
import Observation
import SwiftUI

/// The one app window — System Settings idiom: icon-tile sidebar, grouped detail.
@MainActor
final class MainWindowController: NSWindowController {
    private let model: MainWindowModel

    init(
        store: HistoryStore?,
        onRetry: @escaping (DictationRecord) -> Void,
        onCorrect: @escaping (DictationRecord, _ original: String, _ fixed: String) -> Void,
        onDeleteAllHistory: @escaping () -> Void,
        onRunSetup: @escaping () -> Void
    ) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: JotUI.Settings.windowWidth, height: JotUI.Settings.windowHeight),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        let model = MainWindowModel { [weak window] title in window?.title = title }
        self.model = model
        window.title = model.selection.title
        window.titlebarAppearsTransparent = true
        // The pane header names the pane; the title stays set for Window menu and VoiceOver.
        window.titleVisibility = .hidden
        window.center()
        window.setFrameAutosaveName("MainWindow")
        super.init(window: window)
        window.contentView = NSHostingView(rootView: MainView(
            model: model,
            store: store,
            onRetry: onRetry,
            onCorrect: onCorrect,
            onDeleteAllHistory: onDeleteAllHistory,
            onRunSetup: onRunSetup
        ))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(section: MainSection) {
        model.selection = section
        showWindow(nil)
        NSApp.activate()
    }
}

enum MainSection: String, CaseIterable, Identifiable {
    case history, dictionary
    case general, dictation, transcription, privacy, advanced
    case about
    var id: String { rawValue }

    private var meta: (title: String, subtitle: String, icon: String, color: Color) {
        switch self {
        case .history: ("History", "Everything you've dictated.", "clock.fill", JotUI.Colors.Tile.history)
        case .dictionary: ("Dictionary", "Names and words to always get right.", "character.book.closed.fill", JotUI.Colors.Tile.dictionary)
        case .general: ("General", "Your dictation key and how \(AppIdentity.displayName) starts.", "gearshape.fill", JotUI.Colors.Tile.general)
        case .dictation: ("Dictation", "How dictation sounds, looks and tidies up your words.", "mic.fill", JotUI.Colors.Tile.dictation)
        case .transcription: ("Transcription", "Which service turns your voice into text, and what it needs.", "waveform", JotUI.Colors.Tile.transcription)
        case .privacy: ("Privacy & Storage", "What stays on this Mac and what leaves it.", "hand.raised.fill", JotUI.Colors.Tile.privacy)
        case .advanced: ("Advanced", "Model overrides and fallbacks, for troubleshooting.", "slider.horizontal.3", JotUI.Colors.Tile.advanced)
        case .about: ("About", "", "info.circle.fill", JotUI.Colors.Tile.about)
        }
    }

    var title: String { meta.title }
    var subtitle: String { meta.subtitle }
    var icon: String { meta.icon }
    var tileColor: Color { meta.color }

    static let dataSections: [MainSection] = [.history, .dictionary]
    static let settingsSections: [MainSection] = [.general, .dictation, .transcription, .privacy, .advanced]
}

@MainActor
@Observable
final class MainWindowModel {
    private static let lastSettingsKey = "mainWindow.lastSettingsSection"
    @ObservationIgnored private let onTitleChange: (String) -> Void

    var selection: MainSection = .history {
        didSet {
            onTitleChange(selection.title)
            if MainSection.settingsSections.contains(selection) {
                UserDefaults.standard.set(selection.rawValue, forKey: Self.lastSettingsKey)
            }
        }
    }

    init(onTitleChange: @escaping (String) -> Void = { _ in }) {
        self.onTitleChange = onTitleChange
    }

    /// The settings pane last looked at, which is where Settings… opens.
    static var lastSettingsSection: MainSection {
        UserDefaults.standard.string(forKey: lastSettingsKey).flatMap(MainSection.init(rawValue:)) ?? .general
    }
}

/// A rounded, softly lit square with a white glyph — the System Settings tile.
struct IconTile: View {
    let symbol: String
    let color: Color
    var size: CGFloat = JotUI.Settings.tileSize
    var glyph: CGFloat = JotUI.Settings.tileGlyph
    var radius: CGFloat = JotUI.Settings.tileRadius

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: glyph, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(color.gradient))
            .accessibilityHidden(true)
    }
}

private struct MainView: View {
    @Bindable var model: MainWindowModel
    let store: HistoryStore?
    let onRetry: (DictationRecord) -> Void
    let onCorrect: (DictationRecord, _ original: String, _ fixed: String) -> Void
    let onDeleteAllHistory: () -> Void
    let onRunSetup: () -> Void

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            sidebar
        } detail: {
            detail
        }
        .frame(minWidth: JotUI.Settings.windowWidth, minHeight: JotUI.Settings.windowHeight)
    }

    private var sidebar: some View {
        List(selection: $model.selection) {
            Section("Library") { ForEach(MainSection.dataSections) { row($0) } }
            Section("Settings") { ForEach(MainSection.settingsSections) { row($0) } }
            Section { row(.about) }
        }
        .safeAreaInset(edge: .top, spacing: 0) { appHeader }
        .navigationSplitViewColumnWidth(JotUI.Settings.sidebarWidth)
        .toolbar(removing: .sidebarToggle)
    }

    private var appHeader: some View {
        HStack(spacing: JotUI.Spacing.xs) {
            if let icon = AboutPane.appIcon {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: JotUI.Settings.sidebarAppIcon, height: JotUI.Settings.sidebarAppIcon)
                    .accessibilityHidden(true)
            }
            Text(AppIdentity.displayName).jotFont(.title)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, JotUI.Spacing.m)
        .padding(.vertical, JotUI.Spacing.xs)
    }

    private func row(_ section: MainSection) -> some View {
        Label { Text(section.title) } icon: {
            IconTile(symbol: section.icon, color: section.tileColor)
        }
        .tag(section)
    }

    @ViewBuilder
    private var detail: some View {
        Group {
            switch model.selection {
            case .history:
                if let store {
                    HeadedPane(section: .history) {
                        HistoryPane(store: store, onRetry: onRetry, onCorrect: onCorrect)
                    }
                } else {
                    ContentUnavailableView(
                        "History unavailable",
                        systemImage: "clock.badge.exclamationmark",
                        description: Text("Quit and reopen \(AppIdentity.displayName). Your recordings are still in the data folder: Advanced, then Show Data in Finder.")
                    )
                }
            case .dictionary:
                HeadedPane(section: .dictionary) { DictionaryView() }
            case .general:
                HeadedPane(section: .general) { GeneralPane() }
            case .dictation:
                HeadedPane(section: .dictation) { DictationPane() }
            case .transcription:
                HeadedPane(section: .transcription) { TranscriptionPane() }
            case .privacy:
                HeadedPane(section: .privacy) { PrivacyPane(onDeleteAllHistory: onDeleteAllHistory) }
            case .advanced:
                HeadedPane(section: .advanced) { AdvancedPane(onRunSetup: onRunSetup) }
            case .about:
                AboutPane()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct HeadedPane<Content: View>: View {
    let section: MainSection
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: JotUI.Spacing.s) {
                IconTile(
                    symbol: section.icon, color: section.tileColor,
                    size: JotUI.Settings.headerTileSize, glyph: JotUI.Settings.headerTileGlyph,
                    radius: JotUI.Settings.headerTileRadius
                )
                VStack(alignment: .leading, spacing: JotUI.Settings.lineGap) {
                    Text(section.title)
                        .jotFont(.headline)
                        .foregroundStyle(JotUI.Colors.onSurface)
                    Text(section.subtitle)
                        .jotFont(.body)
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, JotUI.Spacing.xl)
            .padding(.top, JotUI.Spacing.s)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            content.formStyle(.grouped)
        }
    }
}

/// A destructive button that asks for confirmation first.
private struct ConfirmedButton: View {
    let title: String
    let question: String
    let consequence: String
    let confirmTitle: String
    let action: () -> Void
    @State private var confirming = false

    var body: some View {
        Button(title, role: .destructive) { confirming = true }
            .confirmationDialog(question, isPresented: $confirming, titleVisibility: .visible) {
                Button(confirmTitle, role: .destructive, action: action)
            } message: {
                Text(consequence)
            }
    }
}

// MARK: - General

struct GeneralPane: View {
    @Bindable private var settings = ObservableSettings.shared
    @State private var launchAtLogin = LoginItem.isEnabled
    @State private var launchAtLoginFailed = false
    @State private var checksForUpdates = AppUpdater.shared?.checksOnSchedule ?? false

    var body: some View {
        Form {
            Section {
                Picker("Dictation key", selection: $settings.hotkeyKey) {
                    ForEach(HotkeyKey.allCases, id: \.self) { key in
                        Text(key.displayName).tag(key)
                    }
                }
                Toggle("Double-tap to lock hands-free", isOn: $settings.doubleTapLockEnabled)
            } footer: {
                Text("Hold to talk. Tap Space while holding to go hands-free. Esc cancels.")
            }

            Section {
                Toggle("Start \(AppIdentity.displayName) at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in
                        guard enabled != LoginItem.isEnabled else { return }
                        launchAtLoginFailed = false
                        do {
                            try LoginItem.setEnabled(enabled)
                        } catch {
                            Log.ui.error("launch-at-login toggle failed: \(error)")
                            launchAtLogin = LoginItem.isEnabled
                            launchAtLoginFailed = true
                        }
                    }
                if launchAtLoginFailed {
                    CaptionText(
                        "macOS didn't allow that. Change it in System Settings, under General, then Login Items & Extensions.",
                        isError: true
                    )
                }
            }

            if let updater = AppUpdater.shared {
                Section {
                    Toggle("Check for updates automatically", isOn: $checksForUpdates)
                        .onChange(of: checksForUpdates) { _, enabled in
                            if enabled != updater.checksOnSchedule { updater.checksOnSchedule = enabled }
                        }
                    Button("Check Now") { updater.checkNow() }
                        .disabled(!updater.canCheck)
                } footer: {
                    Text("Off by default. When on, \(AppIdentity.displayName) asks \(UpdateFeed.current?.url.host ?? "its update server") once a day whether there is a newer version, and tells you before installing one. The request carries the app's version and nothing about you or what you dictate.")
                }
            }
        }
        // Login-item state lives in macOS and can change in System Settings while running.
        .onAppear { launchAtLogin = LoginItem.isEnabled }
    }
}

// MARK: - Dictation

struct DictationPane: View {
    @Bindable private var settings = ObservableSettings.shared
    private let downloads = ModelDownloads.shared
    @State private var onDeviceToneReady = AppleIntelligenceRewriter().isAvailable

    private var provider: SettingsStore.TranscriptionProvider { settings.transcriptionProvider }
    private var speechGateInstalled: Bool {
        _ = settings.revision
        return SileroSpeechDetector.isInstalled
    }
    private var toneOnThisMac: Bool { provider != .gemini && settings.toneModel == .onDevice }
    private var toneAvailable: Bool { toneOnThisMac ? onDeviceToneReady : settings.hasGeminiKey }
    private var toneChoiceOffered: Bool { provider != .gemini && (onDeviceToneReady || settings.toneModel == .onDevice) }

    var body: some View {
        Form {
            Section {
                Toggle("Sounds", isOn: $settings.soundsEnabled)
                Toggle("Show resting indicator", isOn: $settings.showIdleIndicator)
            } footer: {
                Text("The indicator rests as a small dot between dictations. Hover over it for a Dictate button, and click that for hands-free. When off, it appears only while you dictate.")
            }

            Section {
                Toggle("Skip recordings with no speech", isOn: speechGateInstalled ? $settings.speechGate : .constant(false))
                    .disabled(!speechGateInstalled)
                if !speechGateInstalled {
                    if downloads.isRunning(.speechDetector) {
                        ProgressView(value: downloads.progress(.speechDetector) ?? 0)
                            .progressViewStyle(.linear)
                    } else {
                        Button("Download Speech Detector (~1.2 MB)") {
                            downloads.start(.speechDetector) { try await SileroSpeechDetector.download(progress: $0) }
                        }
                    }
                    if let failure = downloads.failure(.speechDetector) {
                        CaptionText("The speech detector didn't download: \(failure.localizedDescription)", isError: true)
                    }
                }
            } footer: {
                Text(speechGateInstalled
                     ? "Listens to the finished recording on this Mac — nothing is sent — and drops one with no speech in it. Every transcription model writes something for silence: a \"Thank you.\", a subtitle credit, a repeated phrase. Turn it off if a dictation of yours is ever dropped as silent; everything else works the same either way."
                     : "Listens on this Mac for whether anyone spoke, so no service invents words for silence. Needs a one-time download (~1.2 MB) from huggingface.co — nothing is downloaded until you click Download. Once it is here the switch is on, and you can turn it off.")
            }

            Section {
                Toggle("Smart transcription", isOn: provider.supportsSmart ? $settings.smartTranscriptionEnabled : .constant(false))
                    .disabled(!provider.supportsSmart)
            } footer: {
                if !provider.supportsSmart {
                    Text("\(provider.displayName) transcribes word for word: it has no Smart transcription. Tone matching below can still tidy the text, with a Gemini key or on this Mac.")
                } else {
                    Text("Removes filler words and applies self-corrections (\"at 2 — actually 3\") as it transcribes. When off, you get your words exactly as spoken, unless tone matching below is on, which rewrites either way.")
                    if provider == .gemini {
                        Text("Gemini also takes some sentences as instructions while this is on: say \"delete that\" or \"scratch the last part\" and it may edit the text instead of writing the words.")
                    }
                }
            }

            Section {
                Toggle("Match tone to the app you're in", isOn: toneAvailable ? $settings.smartCleanupPassEnabled : .constant(false))
                    .disabled(!toneAvailable)
                if toneChoiceOffered {
                    Picker("Tone matching runs on", selection: $settings.toneModel) {
                        Text("Gemini").tag(SettingsStore.ToneModel.gemini)
                        Text("This Mac").tag(SettingsStore.ToneModel.onDevice)
                    }
                }
            } header: {
                Text("Tone matching")
            } footer: {
                VStack(alignment: .leading, spacing: JotUI.Spacing.xxs) {
                    if toneOnThisMac, !onDeviceToneReady {
                        Text("Tone matching on this Mac needs Apple Intelligence. Turn it on in System Settings, and give macOS time to download its model.")
                    } else if !toneAvailable {
                        Text(toneChoiceOffered
                             ? "Tone matching needs a Gemini key. Add one in Transcription, or set \"Tone matching runs on\" to This Mac."
                             : "Tone matching needs a Gemini key. Add one in Transcription; it works with every service.")
                    }
                    Text("A second model rewrites the transcript so email reads like email and chat like chat. On Gemini it adds about half a second and sends the transcript text once more. Off by default.")
                    if toneChoiceOffered {
                        Text("On this Mac it runs on Apple Intelligence: nothing is sent and no key is needed, but it takes a second or two, misses more spoken corrections than Gemini does, and leaves dictations over about 100 words as they are.")
                    }
                }
            }

            Section {
                Toggle("Learn words from your edits", isOn: $settings.learnFromEdits)
                Toggle("Use words on screen", isOn: $settings.useScreenContext)
            } footer: {
                VStack(alignment: .leading, spacing: JotUI.Spacing.xxs) {
                    Text("Fix a word \(AppIdentity.displayName) got wrong and it's added to your Dictionary: a capitalisation fix at once, a spelling change the second time you make it. \(AppIdentity.displayName) re-reads only the words it just typed, about 10 seconds later — on this Mac, never sent anywhere. In apps it can't re-read, like terminals, fix the text in History instead.")
                    Text("Words on screen picks up to 30 names and terms from the window you're dictating into — file names, project names — and sends them with that dictation to your transcription service (and tone matching, if on), so they're spelled right. Never from password fields; never secrets, links, bare domains or email addresses. Off by default.")
                    if provider == .parakeet {
                        Text("Parakeet uses your Dictionary only and ignores words on screen (they still ride in tone matching if that's on).")
                    }
                }
            }

            Section {
                Toggle(isOn: $settings.experimentalNoiseHandling) {
                    Text("Better hearing in loud rooms")
                    Text("Judges your voice against the actual room noise instead of a fixed level, and doesn't send a recording that is only room noise.")
                }
                Toggle(isOn: $settings.pasteWaitsForRead) {
                    Text("Check that pasted text was taken")
                    Text("When your words have to be pasted and no app takes them within a second, they stay on the clipboard with a note to press ⌘V.")
                }
            } footer: {
                Text("Both on by default.")
            }

            Section {
                Toggle(isOn: $settings.submitsAfterInsert) {
                    Text("Press Return after inserting")
                    Text("Sends a chat message or a prompt for you: only in the app you began dictating in, and only once \(AppIdentity.displayName) has seen all the words arrive, so it checks pastes too.")
                }
                Toggle(isOn: provider.supportsLive ? $settings.liveTranscription : .constant(false)) {
                    Text("Live transcription")
                    Text(provider.isOnDevice
                         ? "Transcribes as you speak instead of once you finish. If it stumbles, the finished recording is transcribed as usual, so nothing is lost."
                         : "Streams your voice as you speak instead of uploading at the end. If the connection stumbles, it falls back to the normal upload, so nothing is lost.")
                }
                .disabled(!provider.supportsLive)
            } header: {
                Text("Experimental")
            } footer: {
                VStack(alignment: .leading, spacing: JotUI.Spacing.xxs) {
                    if !provider.supportsLive {
                        Text("\(provider.displayName) has no streaming here, so Live transcription is off while it transcribes.")
                    }
                    Text("Both off by default.")
                    if provider.supportsLive {
                        let liveStats = LiveStats(provider: provider)
                        if let summary = liveStats.summary { Text(summary) }
                        if settings.liveTranscription, let paused = liveStats.pauseNotice { Text(paused) }
                    }
                }
            }
        }
        // Apple Intelligence is toggled in System Settings, so refresh on appear.
        .onAppear { onDeviceToneReady = AppleIntelligenceRewriter().isAvailable }
    }
}

/// The languages the user dictates in (`SpokenLanguages`).
private struct SpokenLanguagesSection: View {
    let settings: ObservableSettings

    private var chosen: [SpokenLanguages.Language] {
        SpokenLanguages.catalog.filter { settings.spokenLanguages.codes.contains($0.code) }
    }
    private var summary: String {
        chosen.isEmpty ? "Any language" : chosen.map(\.name).formatted(.list(type: .and, width: .narrow))
    }
    private var warning: String? {
        let provider = settings.transcriptionProvider
        if provider == .appleSpeech, chosen.count > 1 {
            return "Apple Speech hears one language at a time, the one chosen above."
        }
        let unheard = settings.spokenLanguages.unheard(by: provider, gguf: SettingsStore().ggufModel)
        guard !unheard.isEmpty else { return nil }
        let names = unheard.map(\.name).formatted(.list(type: .and))
        return "\(settings.modelName(for: provider)) has no \(names). It will write something else instead: choose another service for \(unheard.count == 1 ? "it" : "them")."
    }

    var body: some View {
        Section {
            LabeledContent("Languages you speak") {
                Menu(summary) {
                    Button("Any language") { settings.spokenLanguages = .automatic }
                    Divider()
                    ForEach(SpokenLanguages.catalog.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }) { language in
                        Toggle(language.name, isOn: Binding(
                            get: { settings.spokenLanguages.codes.contains(language.code) },
                            set: { on in
                                let others = settings.spokenLanguages.codes.filter { $0 != language.code }
                                settings.spokenLanguages = SpokenLanguages(on ? others + [language.code] : others)
                            }
                        ))
                    }
                }
                .fixedSize()
            }
            if let warning { CaptionText(warning, isError: true) }
        } footer: {
            Text("Choose every language you dictate in. An answer written in another alphabet is asked for again and never typed, and services that can be told the language are. With Any language, the model decides from the sound alone, which for a word or two can go wrong.")
        }
    }
}

// MARK: - Privacy & Storage

struct PrivacyPane: View {
    let onDeleteAllHistory: () -> Void
    @Bindable private var settings = ObservableSettings.shared

    private var provider: SettingsStore.TranscriptionProvider { settings.transcriptionProvider }
    private var toneUsesGemini: Bool {
        settings.smartCleanupPassEnabled && (provider == .gemini || (settings.toneModel == .gemini && settings.hasGeminiKey))
    }
    private var toneUsesOnDevice: Bool {
        settings.smartCleanupPassEnabled && provider != .gemini && settings.toneModel == .onDevice
    }

    private var audioDestination: String {
        switch provider {
        case .gemini: "Sent to Google's Gemini API with your key"
        case .meta: "Sent to Meta (api.meta.ai) with your key"
        case .microsoft: "Sent to your Azure Speech resource with your key"
        case .elevenLabs: "Sent to ElevenLabs (api.elevenlabs.io) with your key"
        case .openAI: "Sent to OpenAI (api.openai.com) with your key"
        case .xai: "Sent to xAI (api.x.ai), the company behind Grok, with your key"
        case .openRouter: "Sent to OpenRouter (openrouter.ai) with your key, and on to the company serving the model"
        case .parakeet, .appleSpeech, .gguf: "Never leaves — transcribed on this Mac"
        }
    }

    private var transcriptDestination: String {
        if toneUsesGemini { return "Sent to Google (Gemini), once, for tone matching" }
        if toneUsesOnDevice { return "Never leaves — tone matching runs on Apple Intelligence on this Mac" }
        return "Never leaves this Mac"
    }

    private var dictionaryDestination: String {
        if !provider.isOnDevice {
            let alsoTone = toneUsesGemini && provider != .gemini ? ", and to Google (Gemini) for tone matching" : ""
            return "Sent with the audio to \(provider.displayName), so names are spelled right as you speak" + alsoTone
        }
        if toneUsesGemini { return "Sent to Google (Gemini) for tone matching; applied on this Mac otherwise" }
        return "Stay on this Mac, where they are applied"
    }

    private var screenTermsDestination: String {
        guard settings.useScreenContext else { return "Off — nothing from your windows is read" }
        if !provider.isOnDevice || toneUsesGemini {
            return "Up to 30 names and terms from the active window sent per dictation (secrets and links scrubbed)"
        }
        return "Up to 30 names and terms from the active window — used on this Mac only"
    }

    private var networkSummary: String {
        let never = "No middleman server, no account, no analytics, no screenshots, no keystroke logging. "
        if provider.isOnDevice {
            return never + (toneUsesGemini
                ? "Recordings stay on this Mac; only tone matching talks to Google (Gemini) with your key."
                : "Everything runs on this Mac, so \(AppIdentity.displayName) needs no network at all for dictation.")
        }
        let alsoTone = toneUsesGemini && provider != .gemini ? ", and to Google (Gemini) for tone matching with your Gemini key" : ""
        return never + "\(AppIdentity.displayName) talks only to the service you picked in Transcription, with your own key" + alsoTone + "."
    }

    var body: some View {
        Form {
            Section {
                Picker("Keep audio recordings", selection: $settings.audioRetentionDays) {
                    Text("Never (disables Retry)").tag(-1)
                    Text("24 hours").tag(1)
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                    Text("Forever").tag(0)
                }
            } footer: {
                Text("Transcripts stay in History until you delete them.")
            }

            Section {
                LabeledContent("Audio") { Text(audioDestination) }
                LabeledContent("Transcript text") { Text(transcriptDestination) }
                LabeledContent("Dictionary terms") { Text(dictionaryDestination) }
                LabeledContent("Words on screen") { Text(screenTermsDestination) }
                LabeledContent("History and settings") { Text("Stay on this Mac") }
            } header: {
                Text("What leaves your Mac")
            } footer: {
                Text(networkSummary)
            }

            Section {
                ConfirmedButton(
                    title: "Remove All API Keys…",
                    question: "Remove all API keys?",
                    consequence: "Every saved API key is removed from your Keychain. Cloud services stop working until you add a key again.",
                    confirmTitle: "Remove All API Keys"
                ) {
                    for account in KeychainStore.Account.allCases {
                        KeychainStore.deleteAPIKey(account: account, notify: true)
                    }
                }
                ConfirmedButton(
                    title: "Delete All History…",
                    question: "Delete all dictation history?",
                    consequence: "Audio, transcripts and what \(AppIdentity.displayName) learned from your edits, including the words you told it not to learn, are removed from this Mac. Your Dictionary stays.",
                    confirmTitle: "Delete History",
                    action: onDeleteAllHistory
                )
            }
        }
    }
}

// MARK: - API Key entry

enum KeyStatus { case missing, stored, validating, valid, invalid, saveFailed, savedOffline }

private struct KeyStatusBadge: View {
    let status: KeyStatus

    var body: some View {
        Group {
            switch status {
            case .missing: Image(systemName: "key.slash").foregroundStyle(.secondary)
            case .stored, .savedOffline: Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
            case .validating: ProgressView().controlSize(.small)
            case .valid: Image(systemName: "checkmark.circle.fill").foregroundStyle(JotUI.Colors.success)
            case .invalid, .saveFailed: Image(systemName: "xmark.circle.fill").foregroundStyle(JotUI.Colors.error)
            }
        }
        .accessibilityLabel(label)
    }

    private var label: String {
        switch status {
        case .missing: "No key saved"
        case .stored: "Key saved"
        case .savedOffline: "Key saved, not checked yet"
        case .validating: "Checking the key"
        case .valid: "Key checked and working"
        case .invalid: "Key not accepted"
        case .saveFailed: "Key not saved"
        }
    }
}

/// Shared key entry + validation + Keychain save/remove rows used by Gemini and every cloud service.
private struct ProviderKeyRows: View {
    let provider: SettingsStore.TranscriptionProvider
    let account: KeychainStore.Account
    var microsoftResource: String = ""
    var extraError: String? = nil
    var beforeSave: () -> Void = {}

    private let settings = ObservableSettings.shared
    @State private var key = ""
    @State private var status: KeyStatus

    init(
        provider: SettingsStore.TranscriptionProvider,
        account: KeychainStore.Account,
        microsoftResource: String = "",
        extraError: String? = nil,
        beforeSave: @escaping () -> Void = {}
    ) {
        self.provider = provider
        self.account = account
        self.microsoftResource = microsoftResource
        self.extraError = extraError
        self.beforeSave = beforeSave
        self._status = State(initialValue: KeychainStore.hasKey(account) ? .stored : .missing)
    }

    private var hasStoredKey: Bool { status == .stored || status == .valid || status == .savedOffline }
    private var canSave: Bool { !key.trimmingCharacters(in: .whitespaces).isEmpty && extraError == nil }

    var body: some View {
        HStack {
            SecureField(
                "\(provider.displayName) API key",
                text: $key,
                prompt: Text(hasStoredKey ? "••••••••  (stored in Keychain)" : "Paste your \(provider.displayName) API key")
            )
            .font(JotUI.TypeScale.code)
            KeyStatusBadge(status: status)
        }
        if !key.isEmpty, let extraError, microsoftResource.isEmpty {
            CaptionText(extraError, isError: true)
        }
        if let note {
            CaptionText(note.text, isError: note.isError)
        }
        HStack {
            Button("Save & Validate", action: saveAndValidate)
                .disabled(!canSave || status == .validating)
            if hasStoredKey {
                ConfirmedButton(
                    title: "Remove Key…",
                    question: "Remove the saved \(provider.displayName) API key?",
                    consequence: "It is removed from your Keychain, and \(provider.displayName) stops working until you add a key again.",
                    confirmTitle: "Remove Key"
                ) {
                    KeychainStore.deleteAPIKey(account: account, notify: true)
                    key = ""
                    status = .missing
                }
            }
            Spacer()
            if let keyPage = provider.keyPage {
                Link("Get a key", destination: keyPage).jotFont(.labelSmall)
            }
        }
        // Keep badge truthful when keys change elsewhere (onboarding or Privacy → Remove All API Keys).
        .onChange(of: settings.revision) { _, _ in
            let present = KeychainStore.hasKey(account)
            if !present && hasStoredKey { status = .missing }
            else if present && status == .missing { status = .stored }
        }
    }

    private var note: (text: String, isError: Bool)? {
        switch status {
        case .invalid:
            if !key.isEmpty, let problem = APIKeyText.problem(APIKeyText.clean(key)) { return (problem, true) }
            return KeychainStore.hasKey(account)
                ? ("That key didn't work. Your saved key is unchanged.", true)
                : ("\(provider.displayName) didn't accept that key.", true)
        case .saveFailed:
            return ("The key validated but couldn't be saved to your Keychain. Try again.", true)
        case .savedOffline:
            return ("Couldn't check it just now. The key is saved, and it'll be checked on your first dictation.", false)
        case .missing where KeychainStore.isSavedKeyUnreadable(account):
            return ("\(AppIdentity.displayName) can't read the key an earlier version saved. Paste it again.", false)
        default:
            return nil
        }
    }

    private func saveAndValidate() {
        let typed = key
        let candidate = APIKeyText.clean(typed)
        guard APIKeyText.problem(candidate) == nil else {
            status = .invalid
            return
        }
        beforeSave()
        let chosen = provider
        let resource = microsoftResource
        status = .validating
        Task {
            let check = await ProviderServices.validate(chosen, key: candidate, microsoftResource: resource)
            let outcome: KeyStatus
            switch check {
            case .valid, .unreachable:
                // Never drop a validated key even if the user switched cards while checking.
                let saved = KeychainStore.saveAPIKey(candidate, account: account)
                outcome = !saved ? .saveFailed : check == .valid ? .valid : .savedOffline
            case .rejected:
                outcome = .invalid
            }
            if outcome != .invalid && outcome != .saveFailed, key == typed { key = "" }
            status = outcome
        }
    }
}

private struct GeminiKeySection: View {
    private let settings = ObservableSettings.shared
    private var provider: SettingsStore.TranscriptionProvider { settings.transcriptionProvider }

    var body: some View {
        Section {
            ProviderKeyRows(provider: .gemini, account: .gemini)
        } header: {
            Text(provider == .gemini ? "Gemini API key" : "Gemini API key — tone matching")
        } footer: {
            Text(provider == .gemini
                 ? "Stored in your Mac's Keychain and only ever sent to Google."
                 : "Optional while \(provider.displayName) transcribes: Gemini is then used only to match tone to the app you're in, when that is on in Dictation. Stored in your Mac's Keychain and only ever sent to Google.")
        }
    }
}

// MARK: - Advanced

struct AdvancedPane: View {
    let onRunSetup: () -> Void
    @Bindable private var settings = ObservableSettings.shared
    private let rawSettings = SettingsStore()
    private static let defaultConfig = GeminiConfig()

    // Override fields are drafts: they commit on Return, leaving the field, or Apply,
    // and only when valid so half-typed hosts/models never become live config.
    @State private var endpoint = SettingsStore().endpointOverride ?? ""
    @State private var transcribeModel = SettingsStore().transcribeModelOverride ?? ""
    @State private var cleanupModel = SettingsStore().cleanupModelOverride ?? ""
    @State private var appliedEndpoint = SettingsStore().endpointOverride
    @State private var appliedTranscribeModel = SettingsStore().transcribeModelOverride
    @State private var appliedCleanupModel = SettingsStore().cleanupModelOverride

    private enum OverrideField: Hashable { case endpoint, transcribeModel, cleanupModel }
    @FocusState private var focusedOverride: OverrideField?

    private var endpointProblem: String? { GeminiConfig.endpointOverrideProblem(endpoint) }
    private var transcribeModelProblem: String? { GeminiConfig.modelOverrideProblem(transcribeModel) }
    private var cleanupModelProblem: String? { GeminiConfig.modelOverrideProblem(cleanupModel) }
    private var provider: SettingsStore.TranscriptionProvider { settings.transcriptionProvider }

    private static func normalized(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private var overridesPending: Bool {
        Self.normalized(endpoint) != appliedEndpoint
            || Self.normalized(transcribeModel) != appliedTranscribeModel
            || Self.normalized(cleanupModel) != appliedCleanupModel
    }

    var body: some View {
        Form {
            if provider != .gemini && !provider.isOnDevice {
                ServiceModelSection(provider: provider).id(provider)
            }

            Section {
                overrideField("Endpoint", text: $endpoint, prompt: Self.defaultConfig.endpoint.absoluteString,
                              field: .endpoint, problem: endpointProblem, applied: appliedEndpoint)
                if provider == .gemini {
                    overrideField("Transcription model", text: $transcribeModel, prompt: Self.defaultConfig.transcribeModel,
                                  field: .transcribeModel, problem: transcribeModelProblem, applied: appliedTranscribeModel)
                }
                overrideField("Tone matching model", text: $cleanupModel, prompt: Self.defaultConfig.cleanupModel,
                              field: .cleanupModel, problem: cleanupModelProblem, applied: appliedCleanupModel)
                HStack {
                    if overridesPending { CaptionText("Not applied yet") }
                    Spacer()
                    Button("Apply", action: applyOverrides).disabled(!overridesPending)
                }
            } header: {
                Text(provider == .gemini ? "Gemini" : "Gemini — tone matching")
            } footer: {
                Text(provider == .gemini
                     ? "Override a model here if Google renames one and dictation starts failing. Leave blank for the defaults; changes apply on Return, on leaving the field, or with Apply."
                     : "Used when tone matching runs on Gemini. Leave blank for the defaults; changes apply on Return, on leaving the field, or with Apply.")
            }
            .onChange(of: focusedOverride) { previous, _ in
                if previous != nil { applyOverrides() }
            }

            Section {
                HStack {
                    Button("Run Setup Again", action: onRunSetup)
                    Button("Show Data in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([FileLayout.appSupportRoot])
                    }
                }
            } header: {
                Text("Troubleshooting")
            } footer: {
                Text("Setup walks through the service, microphone and permissions again. Your History and recordings live in the data folder.")
            }
        }
    }

    @ViewBuilder
    private func overrideField(
        _ label: String,
        text: Binding<String>,
        prompt: String,
        field: OverrideField,
        problem: String?,
        applied: String?
    ) -> some View {
        TextField(label, text: text, prompt: Text(prompt))
            .font(JotUI.TypeScale.code)
            .focused($focusedOverride, equals: field)
            .onSubmit(applyOverrides)
        if let problem {
            let live = Self.normalized(text.wrappedValue) == applied
            CaptionText(live ? "Still in use, so fix or clear it. \(problem)" : "Not applied. \(problem)", isError: true)
        }
    }

    private func applyOverrides() {
        if endpointProblem == nil, Self.normalized(endpoint) != appliedEndpoint {
            appliedEndpoint = Self.normalized(endpoint)
            rawSettings.setEndpointOverride(appliedEndpoint)
        }
        if transcribeModelProblem == nil, Self.normalized(transcribeModel) != appliedTranscribeModel {
            appliedTranscribeModel = Self.normalized(transcribeModel)
            rawSettings.setTranscribeModelOverride(appliedTranscribeModel)
        }
        if cleanupModelProblem == nil, Self.normalized(cleanupModel) != appliedCleanupModel {
            appliedCleanupModel = Self.normalized(cleanupModel)
            rawSettings.setCleanupModelOverride(appliedCleanupModel)
        }
    }
}

private struct ServiceModelSection: View {
    let provider: SettingsStore.TranscriptionProvider
    private let settings = ObservableSettings.shared
    private let rawSettings = SettingsStore()
    @State private var draft = ""
    @State private var applied: String?
    @FocusState private var focused: Bool

    private var problem: String? { SettingsStore.modelOverrideProblem(draft, for: provider) }
    private var normalized: String? {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var body: some View {
        Section {
            TextField("Model", text: $draft, prompt: Text(ProviderServices.defaultModel(for: provider)))
                .font(JotUI.TypeScale.code)
                .focused($focused)
                .onSubmit(apply)
            if let problem {
                CaptionText("Not applied. \(problem)", isError: true)
            }
            HStack {
                if normalized != applied { CaptionText("Not applied yet") }
                Spacer()
                Button("Apply", action: apply)
                    .disabled(normalized == applied || problem != nil)
            }
        } header: {
            Text(provider.displayName)
        } footer: {
            Text(footer)
        }
        .onAppear(perform: syncFromStore)
        .onChange(of: settings.revision) { _, _ in
            if !focused { syncFromStore() }
        }
        .onChange(of: focused) { wasFocused, _ in
            if wasFocused { apply() }
        }
    }

    private func syncFromStore() {
        let current = rawSettings.modelOverride(for: provider)
        guard current != applied else { return }
        applied = current
        draft = current ?? ""
    }

    private var footer: String {
        if provider == .openRouter {
            return "Leave blank for \(ProviderServices.defaultModel(for: provider)). Type any other OpenRouter model as vendor/model — the picker in Transcription offers only the supported ones."
        }
        var text = "Leave blank for \(ProviderServices.defaultModel(for: provider)). Pin another model here when \(provider.displayName) renames one or ships a newer one."
        if provider == .microsoft {
            text += " Live uses the streaming deployment set in Transcription."
        }
        return text
    }

    private func apply() {
        guard problem == nil, normalized != applied else { return }
        applied = normalized
        rawSettings.setModelOverride(normalized, for: provider)
    }
}

// MARK: - Transcription

struct TranscriptionPane: View {
    typealias Provider = SettingsStore.TranscriptionProvider

    @Bindable private var settings = ObservableSettings.shared
    private let rawSettings = SettingsStore()
    private let downloads = ModelDownloads.shared

    // Azure fields are drafts (commit on Return, focus loss, disappear, or Save).
    @State private var resource = SettingsStore().microsoftResource
    @State private var deployment = SettingsStore().microsoftStreamingDeployment
    private enum AzureField: Hashable { case resource, deployment }
    @FocusState private var focusedAzureField: AzureField?

    @State private var parakeetPreparing = false
    @State private var appleLocales: [Locale] = []
    @State private var appleInstalled: Set<String> = []
    /// Held as a BCP-47 tag because framework `Locale` identifiers use underscores (`en_IE`).
    @State private var appleLanguageTag: String?
    @State private var appleDefaultResolvedTag: String?
    @State private var appleDefaultChecked = false
    @State private var appleAvailable = AppleSpeech.isAvailable

    private var provider: Provider { settings.transcriptionProvider }
    private var parakeetInstalled: Bool {
        _ = settings.revision
        return ParakeetModel.isInstalled(settings.parakeetVariant)
    }
    private var ctcInstalled: Bool {
        _ = settings.revision
        return ParakeetVocabulary.isInstalled
    }

    var body: some View {
        Form {
            serviceGroup("Cloud services", Provider.offered.filter { !$0.isOnDevice })
            if provider == .gemini {
                GeminiKeySection()
            } else if !provider.isOnDevice {
                setupSection
            }
            serviceGroup("On this Mac", Provider.offered.filter(\.isOnDevice))
            if provider.isOnDevice { setupSection }
            if provider != .gemini { GeminiKeySection() }
            SpokenLanguagesSection(settings: settings)
        }
        .onAppear {
            refreshAppleSpeech()
            Task { parakeetPreparing = await ParakeetModel.isPreparing() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .parakeetReadinessDidChange).receive(on: RunLoop.main)) { note in
            parakeetPreparing = note.object as? ParakeetModel.Readiness == .preparing
        }
        .onReceive(NotificationCenter.default.publisher(for: .gtSettingDidChange).receive(on: RunLoop.main)) { note in
            if let key = note.object as? String, key == "appleSpeechLocale" || key == "appleSpeechInstalled" {
                refreshAppleSpeech()
            }
        }
    }

    private var setupSection: some View {
        Section {
            if provider == .parakeet {
                parakeetRows
            } else if provider == .appleSpeech {
                appleSpeechRows
            } else if provider == .gguf {
                ggufRows
            } else if let account = provider.keychainAccount {
                if provider == .microsoft { microsoftRows }
                if provider == .openRouter { OpenRouterModelPicker() }
                ProviderKeyRows(
                    provider: provider,
                    account: account,
                    microsoftResource: resource,
                    extraError: provider == .microsoft ? Microsoft.resourceNameProblem(resource) : nil,
                    beforeSave: commitMicrosoft
                )
                .id(provider)
            }
        } header: {
            Text(provider.isOnDevice ? "On-device model" : "\(provider.displayName) setup")
        }
    }

    @ViewBuilder
    private func serviceGroup(_ title: String, _ options: [Provider]) -> some View {
        Section {
            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: JotUI.Spacing.s), GridItem(.flexible(), spacing: JotUI.Spacing.s)],
                spacing: JotUI.Spacing.s
            ) {
                ForEach(options, id: \.self) { option in
                    ServiceCard(
                        provider: option,
                        modelName: settings.modelName(for: option),
                        selected: option == provider,
                        ready: settings.isProviderReady(option, appleSpeechReady: appleSpeechReady),
                        blocker: blocker(for: option),
                        preparing: (option == .parakeet && parakeetPreparing)
                            || (option == .appleSpeech && downloads.isRunning(.appleSpeech))
                    ) {
                        withAnimation(JotMotion.fastEffects) { settings.transcriptionProvider = option }
                    }
                }
            }
            .padding(.vertical, JotUI.Spacing.xxs)
        } header: {
            Text(title)
        } footer: {
            if options.contains(provider) { Text(footer) }
        }
    }

    private func blocker(for option: Provider) -> String {
        switch option {
        case .parakeet: "Not downloaded"
        case .appleSpeech: appleAvailable ? "Language not installed" : "Not on this Mac"
        case .gguf: !TranscribeNative.isAvailable ? "Not in this build" : (settings.ggufModelID == nil ? "No model chosen" : "Not downloaded")
        default: "Needs a key"
        }
    }

    // MARK: Microsoft Azure fields

    @ViewBuilder
    private var microsoftRows: some View {
        TextField("Azure resource", text: $resource, prompt: Text("my-speech-resource"))
            .font(JotUI.TypeScale.code)
            .focused($focusedAzureField, equals: .resource)
            .onSubmit(commitMicrosoft)
        if !resource.isEmpty, let problem = Microsoft.resourceNameProblem(resource) {
            CaptionText(problem, isError: true)
        }
        TextField("Live deployment", text: $deployment, prompt: Text(Microsoft.defaultStreamingDeployment))
            .font(JotUI.TypeScale.code)
            .focused($focusedAzureField, equals: .deployment)
            .onSubmit(commitMicrosoft)
            .onChange(of: focusedAzureField) { previous, _ in
                if previous != nil { commitMicrosoft() }
            }
            .onDisappear(perform: commitMicrosoft)
    }

    private func commitMicrosoft() {
        if Microsoft.resourceNameProblem(resource) == nil, resource != rawSettings.microsoftResource {
            rawSettings.setMicrosoftResource(resource)
        }
        if deployment != rawSettings.microsoftStreamingDeployment {
            rawSettings.setMicrosoftStreamingDeployment(deployment)
        }
    }

    // MARK: On-device models

    @ViewBuilder
    private func downloadBar(_ item: ModelDownloads.Item) -> some View {
        let fraction = downloads.progress(item) ?? 0
        ProgressView(value: fraction)
        Text(fraction.formatted(.percent.precision(.fractionLength(0))))
            .jotFont(.labelSmall)
            .monospacedDigit()
    }

    @ViewBuilder
    private var parakeetRows: some View {
        let variant = settings.parakeetVariant
        Picker("Model", selection: $settings.parakeetVariant) {
            ForEach(ParakeetVariant.allCases, id: \.self) { option in
                Text(ParakeetModel.isInstalled(option)
                     ? option.displayName
                     : "\(option.displayName) — \(option.downloadSize)")
                    .tag(option)
            }
        }
        .disabled(downloads.isRunning(.parakeet))
        .onChange(of: settings.parakeetVariant) { _, _ in downloads.clearFailure(.parakeet) }

        CaptionText(variant.summary)
        HStack {
            if downloads.isRunning(.parakeet) {
                downloadBar(.parakeet)
            } else if parakeetInstalled, parakeetPreparing {
                ProgressView().controlSize(.small)
                CaptionText("Getting \(variant.displayName) ready for the Neural Engine — one time only, can take a few minutes.")
                Spacer()
            } else if parakeetInstalled {
                Label("Model on this Mac", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(JotUI.Colors.success)
                Spacer()
                removeParakeetButton("Remove Model…", variant)
            } else {
                Button("Download \(variant.displayName) (\(variant.downloadSize))") {
                    downloads.start(.parakeet) { try await ParakeetModel.download(variant, progress: $0) }
                }
                Spacer()
            }
        }
        ForEach(ParakeetVariant.allCases.filter { $0 != variant && ParakeetModel.isInstalled($0) }, id: \.self) { other in
            HStack {
                CaptionText("\(other.displayName) is also on this Mac")
                Spacer()
                removeParakeetButton("Remove…", other).controlSize(.small)
            }
        }
        if downloads.failure(.parakeet) != nil {
            CaptionText("The download didn't finish. Check your connection and try again.", isError: true)
        }
        Toggle("Let the Dictionary guide the model", isOn: $settings.parakeetVocabularyBoosting)
            .onChange(of: settings.parakeetVocabularyBoosting) { _, on in
                if on, !ParakeetVocabulary.isInstalled { downloadVocabularyModel() }
            }
        HStack {
            if downloads.isRunning(.parakeetVocabulary) {
                downloadBar(.parakeetVocabulary)
            } else {
                CaptionText(settings.parakeetVocabularyBoosting
                            ? (ctcInstalled
                               ? "Your Dictionary words guide the model while it transcribes, instead of only correcting its text afterwards. This decodes the recording differently, so transcripts may change slightly."
                               : "Needs a second, smaller model, downloaded from Hugging Face.")
                            : "Your Dictionary corrects the text after the model has run.")
                Spacer()
                if settings.parakeetVocabularyBoosting, !ctcInstalled {
                    Button("Download", action: downloadVocabularyModel)
                } else if ctcInstalled, !settings.parakeetVocabularyBoosting {
                    ConfirmedButton(
                        title: "Remove…",
                        question: "Remove the second Parakeet model?",
                        consequence: "It is downloaded again the next time you let the Dictionary guide the model.",
                        confirmTitle: "Remove Model",
                        action: ParakeetVocabulary.remove
                    )
                    .controlSize(.small)
                }
            }
        }
        if let failure = downloads.failure(.parakeetVocabulary) {
            CaptionText("The second model didn't download, so the Dictionary is back to correcting afterwards: \(failure.localizedDescription)", isError: true)
        }
        idleUnloadRows
    }

    private func removeParakeetButton(_ title: String, _ variant: ParakeetVariant) -> some View {
        ConfirmedButton(
            title: title,
            question: "Remove \(variant.displayName)?",
            consequence: "Using it again means downloading it again (\(variant.downloadSize)).",
            confirmTitle: "Remove Model"
        ) {
            ParakeetModel.remove(variant)
        }
    }

    @ViewBuilder
    private var idleUnloadRows: some View {
        Toggle("Unload the model when idle", isOn: $settings.unloadLocalModelWhenIdle)
        if settings.unloadLocalModelWhenIdle {
            Picker("Unload after", selection: $settings.localModelIdleMinutes) {
                ForEach(Self.idleChoices(including: settings.localModelIdleMinutes), id: \.self) { minutes in
                    Text(Duration.seconds(minutes * 60)
                        .formatted(.units(allowed: [.hours, .minutes], width: .wide)))
                        .tag(minutes)
                }
            }
        }
        CaptionText(settings.unloadLocalModelWhenIdle
                    ? "Frees a few hundred megabytes once the model has gone unused that long. The next dictation reloads it, which takes a few seconds."
                    : "The model stays loaded, so every dictation starts immediately.")
    }

    private static func idleChoices(including current: Int) -> [Int] {
        let offered = [5, 15, 30, 60, 120]
        return offered.contains(current) ? offered : (offered + [current]).sorted()
    }

    @ViewBuilder
    private var ggufRows: some View {
        Picker("Model", selection: $settings.ggufModelID) {
            Text("None").tag(String?.none)
            ForEach(GGUFCatalog.all, id: \.id) { model in
                Text(GGUFCatalog.isInstalled(model)
                     ? model.displayName
                     : "\(model.displayName) — \(model.downloadSize)")
                    .tag(String?.some(model.id))
            }
        }
        .disabled(downloads.isRunning(.gguf))
        .onChange(of: settings.ggufModelID) { _, _ in downloads.clearFailure(.gguf) }

        if let model = settings.ggufModelID.flatMap(GGUFCatalog.artifact(id:)) {
            CaptionText(model.summary)
            HStack {
                if downloads.isRunning(.gguf) {
                    downloadBar(.gguf)
                } else if GGUFCatalog.isInstalled(model) {
                    Label("Model on this Mac", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(JotUI.Colors.success)
                    Spacer()
                    ConfirmedButton(
                        title: "Remove Model…",
                        question: "Remove \(model.displayName)?",
                        consequence: "Using it again means downloading it again (\(model.downloadSize)).",
                        confirmTitle: "Remove Model"
                    ) {
                        GGUFCatalog.remove(model)
                    }
                } else {
                    Button("Download \(model.displayName) (\(model.downloadSize))") {
                        downloads.start(.gguf) { try await GGUFDownloader.shared.install(model, progress: $0) }
                    }
                    Spacer()
                }
            }
            CaptionText("\(model.licence) · \(model.repository)")
            if let failure = downloads.failure(.gguf) {
                CaptionText((failure as? GGUFDownloader.Failure).map(Self.describe) ?? failure.localizedDescription, isError: true)
            }
        }
        idleUnloadRows
    }

    private static func describe(_ failure: GGUFDownloader.Failure) -> String {
        switch failure {
        case .unreachable(let message), .install(let message): message
        case .rangeMismatch, .tooMuchData, .emptyPiece: "The download didn't arrive intact.\n\n\(GGUFDownloader.failureAdvice)"
        case .cancelled: "Download stopped."
        }
    }

    @ViewBuilder
    private var appleSpeechRows: some View {
        if !appleAvailable {
            Label("Apple Speech isn't available on this Mac. Pick another service.", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(JotUI.Colors.error)
        } else {
            Picker("Language", selection: $appleLanguageTag) {
                Text("Follow the Mac's language").tag(String?.none)
                ForEach(appleLocales, id: \.identifier) { locale in
                    let tag = locale.identifier(.bcp47)
                    let name = locale.localizedString(forIdentifier: locale.identifier) ?? tag
                    Text(appleInstalled.contains(tag) ? name : "\(name) — not downloaded")
                        .tag(String?.some(tag))
                }
            }
            .disabled(downloads.isRunning(.appleSpeech))
            .onChange(of: appleLanguageTag) { _, chosen in
                downloads.clearFailure(.appleSpeech)
                guard chosen != rawSettings.appleSpeechLocale?.identifier(.bcp47) else { return }
                rawSettings.setAppleSpeechLocale(chosen.map(Locale.init(identifier:)))
            }
            CaptionText("Apple's model runs entirely on this Mac. macOS downloads and keeps the language files, which it shares with Dictation, so they take up none of \(AppIdentity.displayName)'s own space.")
            HStack {
                if downloads.isRunning(.appleSpeech) {
                    if downloads.progress(.appleSpeech) != nil {
                        downloadBar(.appleSpeech)
                    } else {
                        ProgressView().controlSize(.small)
                        CaptionText("Asking macOS for the language files…")
                        Spacer()
                    }
                } else if appleSpeechReady {
                    Label("Language ready on this Mac", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(JotUI.Colors.success)
                    Spacer()
                } else if appleLanguageTag == nil, appleDefaultChecked, appleDefaultResolvedTag == nil {
                    CaptionText("Apple Speech has no model for this Mac's language. Pick one above.", isError: true)
                    Spacer()
                } else {
                    Button("Download Language", action: installAppleSpeech)
                    Spacer()
                }
            }
            if let failure = downloads.failure(.appleSpeech) {
                CaptionText(
                    failure is NoAppleSpeechModel
                        ? "Apple Speech has no model for this language."
                        : "macOS couldn't fetch the language files: \(failure.localizedDescription)",
                    isError: true
                )
            }
        }
    }

    private var appleSpeechReady: Bool {
        guard let target = appleLanguageTag ?? appleDefaultResolvedTag else { return false }
        return appleInstalled.contains(target)
    }

    private func refreshAppleSpeech() {
        guard appleAvailable else { return }
        Task {
            let supported = await AppleSpeech.supportedLocales()
            let installed = await AppleSpeech.installedLocales()
            let defaultResolved = await AppleSpeech.resolvedLocale(for: .current)
            await MainActor.run {
                appleLocales = supported.sorted {
                    ($0.localizedString(forIdentifier: $0.identifier) ?? $0.identifier)
                        < ($1.localizedString(forIdentifier: $1.identifier) ?? $1.identifier)
                }
                appleInstalled = Set(installed.map { $0.identifier(.bcp47) })
                appleDefaultResolvedTag = defaultResolved?.identifier(.bcp47)
                appleDefaultChecked = true
                appleLanguageTag = rawSettings.appleSpeechLocale?.identifier(.bcp47)
            }
        }
    }

    private struct NoAppleSpeechModel: Error {}

    private func installAppleSpeech() {
        let requested = appleLanguageTag.map(Locale.init(identifier:)) ?? .current
        downloads.start(.appleSpeech) { progress in
            guard let target = await AppleSpeech.resolvedLocale(for: requested) else { throw NoAppleSpeechModel() }
            try await AppleSpeech.install(target, progress: progress)
        }
    }

    private func downloadVocabularyModel() {
        downloads.start(.parakeetVocabulary) { progress in
            do {
                try await ParakeetVocabulary.download(progress: progress)
            } catch {
                SettingsStore().setParakeetVocabularyBoosting(false)
                throw error
            }
        }
    }

    // MARK: Footer

    private var footer: String {
        switch provider {
        case .gemini:
            return "Recordings go to Google's Gemini API under your own key. The other cloud services work the same way, each with its own key; the ones under On this Mac need no key and no network."
        case .parakeet:
            return "Parakeet runs entirely on this Mac's Neural Engine — after the one-time download from Hugging Face, your recordings never leave it. Your Dictionary always corrects spellings afterwards, and with \"Let the Dictionary guide the model\" on it also guides the model while it transcribes." + Self.sharedNote(provider)
        case .appleSpeech:
            return "Apple's own model runs entirely on this Mac, with no key and no network once its language is here. macOS downloads and keeps the language files itself. Your Dictionary guides the model while it transcribes and corrects spellings afterwards." + Self.sharedNote(provider)
        case .gguf:
            return "A model you choose, running on this Mac's GPU after a one-time download from Hugging Face — for the languages Parakeet doesn't cover. Your recordings never leave the Mac, and your Dictionary guides the model while it transcribes." + Self.sharedNote(provider)
        case .meta:
            return "Recordings go to Meta's Model API (api.meta.ai) under your key and Meta's terms." + Self.sharedNote(provider)
        case .microsoft:
            let regions = Microsoft.batchRegions.dropLast().joined(separator: ", ") + " or " + (Microsoft.batchRegions.last ?? "")
            return "Recordings go to your Azure Speech resource — a Microsoft Foundry resource in \(regions). Live uses its MAI-Transcribe-2-Streaming deployment (a preview, with no SLA)." + Self.sharedNote(provider)
        case .elevenLabs:
            return "Recordings go to ElevenLabs (api.elevenlabs.io) under your key. Dictionary terms are billed as keyterm prompting (+20%)." + Self.sharedNote(provider)
        case .openAI:
            return "Recordings go to OpenAI (api.openai.com) under your key." + Self.sharedNote(provider)
        case .xai:
            return "Recordings go to xAI (api.x.ai), the company behind Grok, under your key." + Self.sharedNote(provider)
        case .openRouter:
            return "Recordings go to OpenRouter (openrouter.ai) under your key, which passes them to the company serving the model you pick below: Google, Meta, Microsoft, OpenAI or xAI. Your OpenRouter privacy settings decide which of them may receive them." + Self.sharedNote(provider)
        }
    }

    private static func sharedNote(_ provider: Provider) -> String {
        var notes: [String] = []
        if !provider.supportsSmart { notes.append("It transcribes word for word: Smart transcription isn't available.") }
        if !provider.supportsLive { notes.append("Live transcription isn't available.") }
        notes.append("Tone matching, when it is on in Dictation, can still tidy the text: on Gemini with a Gemini key, or on this Mac.")
        return " " + notes.joined(separator: " ")
    }
}

/// Generic SF Symbols, tints, and API-key signup pages per transcription service.
extension SettingsStore.TranscriptionProvider {
    private var uiMeta: (symbol: String, tint: Color, keyURL: String?) {
        switch self {
        case .gemini: ("sparkles", JotUI.Colors.Tile.gemini, "https://aistudio.google.com/apikey")
        case .meta: ("infinity", JotUI.Colors.Tile.meta, "https://dev.meta.ai")
        case .microsoft: ("square.grid.2x2.fill", JotUI.Colors.Tile.microsoft, "https://portal.azure.com")
        case .elevenLabs: ("waveform", JotUI.Colors.Tile.elevenLabs, "https://elevenlabs.io/app/settings/api-keys")
        case .openAI: ("circle.hexagongrid.fill", JotUI.Colors.Tile.openAI, "https://platform.openai.com/api-keys")
        case .xai: ("bolt.fill", JotUI.Colors.Tile.xai, "https://console.x.ai")
        case .openRouter: ("arrow.triangle.branch", JotUI.Colors.Tile.openRouter, "https://openrouter.ai/settings/keys")
        case .parakeet: ("cpu", JotUI.Colors.Tile.parakeet, nil)
        case .appleSpeech: ("apple.logo", JotUI.Colors.Tile.appleSpeech, nil)
        case .gguf: ("shippingbox", JotUI.Colors.Tile.gguf, nil)
        }
    }

    var symbol: String { uiMeta.symbol }
    var tint: Color { uiMeta.tint }
    var keyPage: URL? { uiMeta.keyURL.flatMap(URL.init(string:)) }
}

private struct OpenRouterModelPicker: View {
    private let settings = ObservableSettings.shared
    private let rawSettings = SettingsStore()
    @State private var catalog: [OpenRouter.CatalogModel] = []
    @State private var loading = true
    @State private var model = OpenRouter.model

    var body: some View {
        Picker("Model", selection: $model) {
            ForEach(catalog) { entry in Text(entry.name).tag(entry.id) }
            if !catalog.contains(where: { $0.id == model }) { Text(model).tag(model) }
        }
        .disabled(catalog.isEmpty)
        .onChange(of: model) { _, chosen in
            guard chosen != OpenRouter.model else { return }
            rawSettings.setModelOverride(chosen == OpenRouter.defaultModel ? nil : chosen, for: .openRouter)
        }
        .task {
            catalog = await OpenRouter.transcriptionModels()
            loading = false
        }
        .onChange(of: settings.revision) { _, _ in
            if model != OpenRouter.model { model = OpenRouter.model }
        }
        HStack {
            CaptionText(caption)
            Spacer()
            if let browse = URL(string: "https://openrouter.ai/models?output_modalities=transcription") {
                Link("Compare models", destination: browse).jotFont(.labelSmall)
            }
        }
    }

    private var caption: String {
        if loading { return "Loading OpenRouter's speech-to-text models…" }
        if catalog.isEmpty { return "No OpenRouter models to offer right now — you can type one in Advanced." }
        return "\(catalog.count) models. Any other OpenRouter model can be typed in Advanced."
    }
}

private struct ServiceCard: View {
    let provider: SettingsStore.TranscriptionProvider
    let modelName: String
    let selected: Bool
    let ready: Bool
    let blocker: String
    var preparing = false
    let action: () -> Void

    private var capabilities: [String] {
        [provider.isOnDevice ? "On this Mac" : "Cloud"]
            + (provider.supportsSmart ? ["Smart"] : [])
            + (provider.supportsLive ? ["Live"] : [])
    }

    private var readinessText: String {
        preparing ? "Preparing…" : ready ? "Ready" : blocker
    }

    var body: some View {
        SelectableCard(selected: selected, action: action) {
            VStack(alignment: .leading, spacing: JotUI.Spacing.xs) {
                HStack(spacing: JotUI.Spacing.xs) {
                    IconTile(
                        symbol: provider.symbol, color: provider.tint,
                        size: JotUI.Settings.serviceTileSize, glyph: JotUI.Settings.serviceTileGlyph,
                        radius: JotUI.Settings.serviceTileRadius
                    )
                    VStack(alignment: .leading, spacing: JotUI.Settings.lineGap) {
                        Text(provider.displayName)
                            .jotFont(.title)
                            .foregroundStyle(JotUI.Colors.onSurface)
                        Text(modelName)
                            .jotFont(.labelSmall)
                            .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? JotUI.Colors.primary : JotUI.Colors.outlineVariant)
                        .accessibilityHidden(true)
                }
                HStack(spacing: JotUI.Spacing.xxs) {
                    ForEach(capabilities, id: \.self) {
                        PillChip(text: $0, background: JotUI.Colors.surfaceContainer)
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: JotUI.Spacing.xxs) {
                        Circle()
                            .fill(preparing ? JotUI.Colors.primary : ready ? JotUI.Colors.success : JotUI.Colors.outline)
                            .frame(width: JotUI.Onboarding.dotSize, height: JotUI.Onboarding.dotSize)
                        Text(readinessText)
                            .jotFont(.labelSmall)
                            .foregroundStyle(ready ? JotUI.Colors.success : JotUI.Colors.onSurfaceVariant)
                    }
                }
            }
            .padding(JotUI.Spacing.s)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(([provider.displayName, modelName] + capabilities + [readinessText]).joined(separator: ", "))
    }
}

// MARK: - About

struct AboutPane: View {
    static let appIcon: NSImage? = Bundle.main
        .url(forResource: AppIdentity.iconName, withExtension: "icns")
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
                    .frame(width: JotUI.Settings.aboutIcon, height: JotUI.Settings.aboutIcon)
                    .accessibilityHidden(true)
            }
            VStack(spacing: JotUI.Spacing.xxs) {
                Text(AppIdentity.displayName)
                    .jotFont(.display)
                    .foregroundStyle(JotUI.Colors.onSurface)
                Text(version)
                    .jotFont(.body)
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant)
            }
            VStack(spacing: JotUI.Spacing.xxs) {
                HStack(spacing: JotUI.Spacing.xxs) {
                    Text("Created by").foregroundStyle(JotUI.Colors.onSurfaceVariant)
                    if let creator = AppIdentity.creator {
                        if let url = AppIdentity.creatorURL {
                            Link(creator, destination: url)
                        } else {
                            Text(creator).foregroundStyle(JotUI.Colors.onSurfaceVariant)
                        }
                    } else {
                        Link("Ammaar Reshi", destination: JotLinks.author)
                    }
                }
                .jotFont(.body)
                if AppIdentity.creator != nil {
                    // Apache 2.0 derivative: the original stays credited.
                    HStack(spacing: JotUI.Spacing.xxs) {
                        Text("Based on Jot by").foregroundStyle(JotUI.Colors.onSurfaceVariant)
                        Link("Ammaar Reshi", destination: JotLinks.author)
                    }
                    .jotFont(.labelSmall)
                }
            }

            HStack(spacing: JotUI.Spacing.m) {
                Link("Source", destination: JotLinks.repository)
                Link("Privacy", destination: JotLinks.privacy)
                Link("Report a bug", destination: JotLinks.issues)
            }
            .jotFont(.body)

            CaptionText(
                AppIdentity.creator == nil
                    ? "Open source under the Apache License 2.0.\nThis is not an officially supported Google product."
                    : "Open source under the Apache License 2.0.",
                alignment: .center
            )
            .padding(.top, JotUI.Spacing.xs)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
