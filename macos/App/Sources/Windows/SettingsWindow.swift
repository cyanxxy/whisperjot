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
import KeyboardShortcuts
import Observation
import SwiftUI

/// The one app window — System Settings idiom: icon-tile sidebar, grouped detail.
@MainActor
final class MainWindowController: NSWindowController {
    private let model: MainWindowModel

    init(
        store: HistoryStore?,
        onRetry: @escaping (DictationRecord) -> Void,
        onCorrect: @escaping (DictationRecord, _ original: String, _ fixed: String) -> Bool,
        onDeleteAllHistory: @escaping () -> Void,
        onRunSetup: @escaping (OnboardingStep) -> Void,
        dictationKeyLive: @escaping () -> Bool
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
            onRunSetup: onRunSetup,
            dictationKeyLive: dictationKeyLive
        ))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(section: MainSection) {
        model.selection = section
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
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
        case .general: ("General", "Your permissions, dictation key and startup preferences.", "gearshape.fill", JotUI.Colors.Tile.general)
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
    let onCorrect: (DictationRecord, _ original: String, _ fixed: String) -> Bool
    let onDeleteAllHistory: () -> Void
    let onRunSetup: (OnboardingStep) -> Void
    let dictationKeyLive: () -> Bool

    @FocusState private var focusedSection: MainSection?

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: JotUI.Settings.sidebarWidth)
            detail
        }
        .tint(JotUI.Colors.voice)
        .frame(minWidth: JotUI.Settings.windowWidth, minHeight: JotUI.Settings.minWindowHeight)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
            appHeader
            group("Library", sections: MainSection.dataSections)
            group("Settings", sections: MainSection.settingsSections)
            Spacer(minLength: JotUI.Spacing.s)
            Divider()
            row(.about)
        }
        .padding(.horizontal, JotUI.Spacing.s)
        .padding(.bottom, JotUI.Spacing.m)
        .background(JotUI.Colors.surfaceContainer.ignoresSafeArea())
        .overlay(alignment: .trailing) { Divider().ignoresSafeArea() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sidebar")
        // SwiftUI focused(_:equals:) and onMoveCommand, checked 2026-12-30.
        // Leave arrow keys in the detail pane to the active editor.
        .onMoveCommand { direction in
            guard let focusedSection, let index = MainSection.allCases.firstIndex(of: focusedSection) else { return }
            let next: Int
            switch direction {
            case .up: next = index - 1
            case .down: next = index + 1
            default: return
            }
            guard MainSection.allCases.indices.contains(next) else { return }
            model.selection = MainSection.allCases[next]
            self.focusedSection = model.selection
        }
    }

    private func group(_ title: String, sections: [MainSection]) -> some View {
        VStack(alignment: .leading, spacing: JotUI.Settings.lineGap) {
            Text(title)
                .jotFont(.label)
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                .padding(.horizontal, JotUI.Spacing.xs)
                .padding(.bottom, JotUI.Settings.lineGap)
                .accessibilityAddTraits(.isHeader)
            ForEach(sections) { row($0) }
        }
    }

    private var appHeader: some View {
        HStack(spacing: JotUI.Spacing.xs) {
            if let icon = AboutPane.appIcon {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: JotUI.Settings.sidebarAppIcon, height: JotUI.Settings.sidebarAppIcon)
                    .accessibilityHidden(true)
            }
            Text(AppIdentity.displayName).jotFont(.title).foregroundStyle(JotUI.Colors.onSurface).lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, JotUI.Spacing.xs)
        .padding(.top, JotUI.Spacing.xs)
    }

    private func row(_ section: MainSection) -> some View {
        let selected = model.selection == section
        return SidebarButton(
            title: section.title, symbol: section.icon,
            glyphColor: selected ? JotUI.Colors.voice : JotUI.Colors.onSurfaceVariant, selected: selected
        ) { model.selection = section }
        .focused($focusedSection, equals: section)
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
                HeadedPane(section: .general) {
                    GeneralPane(onRunSetup: onRunSetup, dictationKeyLive: dictationKeyLive)
                }
            case .dictation:
                HeadedPane(section: .dictation) { DictationPane() }
            case .transcription:
                HeadedPane(section: .transcription) { TranscriptionPane() }
            case .privacy:
                HeadedPane(section: .privacy) { PrivacyPane(onDeleteAllHistory: onDeleteAllHistory) }
            case .advanced:
                HeadedPane(section: .advanced) { AdvancedPane { onRunSetup(.welcome) } }
            case .about:
                AboutPane()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(JotUI.Colors.windowBackground.ignoresSafeArea())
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
struct ConfirmedButton: View {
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
    let onRunSetup: (OnboardingStep) -> Void
    let dictationKeyLive: () -> Bool
    private let login = LoginItem.shared
    @State private var microphone = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var typing = AccessibilityTrust.grant
    @State private var input: String?
    @State private var shortcutLive = false
    @State private var globeConflict = false
    @State private var launchAtLoginFailed = false
    @State private var checksForUpdates = AppUpdater.shared?.checksOnSchedule ?? false

    var body: some View {
        Form {
            Section {
                StatusRow(icon: "mic.fill", tint: JotUI.Colors.voice, title: "Microphone", detail: microphoneDetail) {
                    Button(microphone == .authorized ? "Test Microphone…" : "Check Access…") {
                        onRunSetup(.microphone)
                    }
                }
                StatusRow(icon: "text.insert", tint: JotUI.Colors.voice, title: "Typing access", detail: typingDetail) {
                    Button(typing == .none ? "Set Up Typing…" : "Check Access…") {
                        onRunSetup(.accessibility)
                    }
                }
            } header: {
                Text("Permissions")
            } footer: {
                Text("The microphone test stays on this Mac.")
            }

            Section {
                Picker("Dictation key", selection: $settings.hotkeyKey) {
                    ForEach(HotkeyKey.allCases, id: \.self) { key in
                        Text(key.displayName).tag(key)
                    }
                }
                if settings.hotkeyKey == .fn, globeConflict {
                    LabeledContent("Set “Press 🌐 key to” to Do Nothing or choose another key.") {
                        Button("Keyboard Settings…") { FnUsageAdvisor.openKeyboardSettings() }
                    }
                }
                Toggle("Double-tap for hands-free dictation", isOn: $settings.doubleTapLockEnabled)
            } footer: {
                Text("Hold to talk. Tap Space while holding to go hands-free. Esc cancels.")
            }

            Section {
                KeyboardShortcuts.Recorder("Paste Last Transcript", name: .pasteLastTranscript)
            } footer: {
                Text("Paste your last dictation in any app without pressing Return. Choose a shortcut that leaves your dictation key free.")
            }

            Section {
                Toggle("Start \(AppIdentity.displayName) at login", isOn: Binding(
                    get: { login.isRegistered },
                    set: { enabled in
                        launchAtLoginFailed = false
                        do {
                            try login.setEnabled(enabled)
                        } catch {
                            Log.ui.error("launch-at-login toggle failed: \(error)")
                            launchAtLoginFailed = true
                        }
                    }
                ))
                if login.requiresApproval {
                    LabeledContent("Waiting for macOS approval") {
                        Button("Open Login Items…") { login.openSettingsIfApprovalRequired() }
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
        // AppKit didBecomeActive and didBecomeKey (Apple, 2026-12-30).
        // Closing setup can return to this pane without changing apps.
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .jotDefaultInputChanged)) { _ in refresh() }
        .onChange(of: settings.revision) { _, _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .jotInputDevicesChanged)) { _ in refresh() }
    }

    private var microphoneDetail: String {
        switch microphone {
        case .authorized: input ?? "No input selected"
        case .denied: "Off in System Settings"
        case .restricted: "Blocked by a managed setting"
        default: "Not requested yet"
        }
    }

    private var typingDetail: String {
        if typing == .none { return "Off in \(AccessibilityTrust.paneName)" }
        if microphone == .authorized, !shortcutLive { return "Typing is allowed. Check shortcut access." }
        return typing == .someApps ? "On for the apps you chose" : "On for all apps"
    }

    private func refresh() {
        login.refresh()
        typing = AccessibilityTrust.grant
        microphone = AVCaptureDevice.authorizationStatus(for: .audio)
        shortcutLive = dictationKeyLive()
        globeConflict = FnUsageAdvisor.globeKeyConflictsWithFn
        let current = AudioInputDevices.currentDefaultID()
        input = microphone == .authorized ? AudioInputDevices.list().first { $0.id == current }?.name : nil
    }
}

// MARK: - Dictation

struct DictationPane: View {
    @Bindable private var settings = ObservableSettings.shared
    private let downloads = ModelDownloads.shared

    private var provider: SettingsStore.TranscriptionProvider { settings.transcriptionProvider }
    private var speechGateInstalled: Bool {
        _ = settings.revision
        return SileroSpeechDetector.isInstalled
    }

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

            if provider != .tinyASR {
                Section {
                    Toggle("Smart transcription", isOn: provider.supportsSmart ? $settings.smartTranscriptionEnabled : .constant(false))
                        .disabled(!provider.supportsSmart)
                } footer: {
                    if !provider.supportsSmart {
                        Text("\(provider.displayName) transcribes word for word: it has no Smart transcription.")
                    } else {
                        Text("Removes filler words and applies self-corrections (\"at 2 — actually 3\") as it transcribes. When off, you get your words exactly as spoken.")
                        if provider == .gemini {
                            Text("Gemini also takes some sentences as instructions while this is on: say \"delete that\" or \"scratch the last part\" and it may edit the text instead of writing the words.")
                        }
                    }
                }
            }

            Section {
                Toggle("Learn words from your edits", isOn: $settings.learnFromEdits)
                if provider != .tinyASR { Toggle("Use words on screen", isOn: $settings.useScreenContext) }
            } footer: {
                VStack(alignment: .leading, spacing: JotUI.Spacing.xxs) {
                    Text("Fix a word \(AppIdentity.displayName) got wrong and it's added to your Dictionary: a capitalisation fix at once, a spelling change the second time you make it. \(AppIdentity.displayName) re-reads only the words it just typed, about 10 seconds later — on this Mac, never sent anywhere. In apps it can't re-read, like terminals, fix the text in History instead.")
                    if provider == .tinyASR {
                        Text("TinyASR applies Dictionary corrections after transcription. It doesn’t use words on screen.")
                    } else if provider == .parakeet {
                        Text("Parakeet uses your Dictionary and ignores words on screen.")
                    } else if provider.isOnDevice {
                        Text("Words on screen uses up to 30 names and terms from the active window on this Mac. Off by default.")
                    } else {
                        Text("Words on screen sends up to 30 names and terms from the active window to the selected service with each dictation. Off by default.")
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
                if provider != .tinyASR {
                    Toggle(isOn: provider.supportsLive ? $settings.liveTranscription : .constant(false)) {
                        Text("Live transcription")
                        Text(provider.isOnDevice
                             ? "Transcribes as you speak instead of once you finish. If it stumbles, the finished recording is transcribed as usual, so nothing is lost."
                             : "Streams your voice as you speak instead of uploading at the end. If the connection stumbles, it falls back to the normal upload, so nothing is lost.")
                    }
                    .disabled(!provider.supportsLive)
                }
            } header: {
                Text("Experimental")
            } footer: {
                VStack(alignment: .leading, spacing: JotUI.Spacing.xxs) {
                    if !provider.supportsLive {
                        Text("\(provider.displayName) has no streaming here, so Live transcription is off while it transcribes.")
                    }
                    Text(provider == .tinyASR ? "Off by default." : "Both off by default.")
                    if provider.supportsLive {
                        let liveStats = LiveStats(provider: provider)
                        if let summary = liveStats.summary { Text(summary) }
                        if settings.liveTranscription, let paused = liveStats.pauseNotice { Text(paused) }
                    }
                }
            }
        }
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
        if provider == .gemini { return "Gemini does not list language hints for \(names). These hints will be omitted." }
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
    @State private var keyRemovalFailed = false
    let onDeleteAllHistory: () -> Void
    @Bindable private var settings = ObservableSettings.shared

    private var provider: SettingsStore.TranscriptionProvider { settings.transcriptionProvider }
    private var audioDestination: String {
        switch provider {
        case .gemini: "Sent to \(settings.geminiConfig.destination) with your Gemini key"
        case .meta: "Sent to Meta (api.meta.ai) with your key"
        case .microsoft: "Sent to your Azure Speech resource with your key"
        case .elevenLabs: "Sent to ElevenLabs (api.elevenlabs.io) with your key"
        case .openAI: "Sent to OpenAI (api.openai.com) with your key"
        case .xai: "Sent to xAI (api.x.ai), the company behind Grok, with your key"
        case .openRouter: "Sent to OpenRouter (openrouter.ai) with your key, and on to the company serving the model"
        case .parakeet, .appleSpeech, .gguf, .tinyASR: "Never leaves — transcribed on this Mac"
        }
    }

    private var dictionaryDestination: String {
        if provider == .gemini { return "Sent with the audio to \(settings.geminiConfig.destination)" }
        if !provider.isOnDevice {
            return "Sent with the audio to \(provider.displayName), so names are spelled right as you speak"
        }
        return "Stay on this Mac, where they are applied"
    }

    private var screenTermsDestination: String {
        guard settings.useScreenContext else { return "Off for transcription" }
        if provider == .tinyASR { return "Unused by TinyASR" }
        if provider == .parakeet { return "Parakeet uses only your Dictionary" }
        if !provider.isOnDevice {
            return "Up to 30 names and terms from the active window sent per dictation (secrets and links scrubbed)"
        }
        return "Up to 30 names and terms from the active window — used on this Mac only"
    }

    private var networkSummary: String {
        let never = "No middleman server, no account, no analytics, no screenshots, no keystroke logging. "
        guard settings.chosenProvider != nil else { return never + "Choose a service in Transcription." }
        if provider.isOnDevice {
            return never + "Everything runs on this Mac, so \(AppIdentity.displayName) needs no network at all for dictation."
        }

        return never + "\(AppIdentity.displayName) talks only to the service you picked in Transcription, with your own key."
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
                if settings.chosenProvider == nil {
                    LabeledContent("Transcription") { Text("No service selected") }
                } else {
                    LabeledContent("Audio") { Text(audioDestination) }
                    LabeledContent("Transcript text") { Text("No further upload after transcription") }
                    LabeledContent("Dictionary terms") { Text(dictionaryDestination) }
                    LabeledContent("Words on screen") { Text(screenTermsDestination) }
                }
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
                    keyRemovalFailed = false
                    for account in KeychainStore.Account.allCases {
                        if !KeychainStore.deleteAPIKey(account: account, notify: true) { keyRemovalFailed = true }
                    }
                }
                if keyRemovalFailed {
                    CaptionText("Some keys couldn’t be removed. Check Keychain Access and try again.", isError: true)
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
            case .stored: Image(systemName: "key").foregroundStyle(JotUI.Colors.onSurfaceVariant)
            case .savedOffline: Image(systemName: "questionmark.circle").foregroundStyle(JotUI.Colors.onSurfaceVariant)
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
        case .savedOffline: "Key saved, unverified"
        case .validating: "Checking the key"
        case .valid: "Key checked"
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
    @State private var validation: Task<Void, Never>?
    @State private var removalFailed = false
    @State private var rejection: String?
    @State private var checkedVersion: UUID?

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

    private var hasStoredKey: Bool { settings.hasKey(account) }
    private var canSave: Bool { !key.trimmingCharacters(in: .whitespaces).isEmpty && extraError == nil }

    var body: some View {
        HStack {
            SecureField(
                "\(provider.displayName) API key",
                text: $key,
                prompt: Text(hasStoredKey ? "••••••••  (stored in Keychain)" : "Paste your \(provider.displayName) API key")
            )
            .font(JotUI.TypeScale.code)
            .disabled(status == .validating)
            KeyStatusBadge(status: status)
        }
        if !key.isEmpty, let extraError, microsoftResource.isEmpty {
            CaptionText(extraError, isError: true)
        }
        if let note {
            CaptionText(note.text, isError: note.isError)
        }
        HStack {
            if status == .validating {
                Button("Cancel", action: cancelCheck)
            } else {
                Button("Save & Check", action: saveAndValidate).disabled(!canSave)
            }
            if hasStoredKey {
                ConfirmedButton(
                    title: "Remove Key…",
                    question: "Remove the saved \(provider.displayName) API key?",
                    consequence: "It is removed from your Keychain, and \(provider.displayName) stops working until you add a key again.",
                    confirmTitle: "Remove Key"
                ) {
                    cancelCheck()
                    removalFailed = !KeychainStore.deleteAPIKey(account: account, notify: true)
                    key = ""
                    resetStatus()
                }
            }
            Spacer()
            if let keyPage = provider.keyPage {
                Link("Get a key", destination: keyPage).jotFont(.labelSmall)
            }
        }
        .onDisappear(perform: cancelCheck)
        .onChange(of: settings.geminiConfig) {
            guard provider == .gemini else { return }
            cancelCheck()
            key = ""
            resetStatus()
        }
        .onChange(of: microsoftResource) { old, new in
            if provider == .microsoft, old.trimmingCharacters(in: .whitespacesAndNewlines) != new.trimmingCharacters(in: .whitespacesAndNewlines) {
                cancelCheck()
            }
        }
        .onChange(of: key) { _, _ in
            if status == .invalid || status == .saveFailed { resetStatus() }
        }
        // Keep badge truthful when keys change elsewhere (onboarding or Privacy → Remove All API Keys).
        .onChange(of: settings.revision) { _, _ in
            let present = KeychainStore.hasKey(account)
            if let checkedVersion, checkedVersion != KeychainStore.credentialVersion(for: account) { resetStatus() }
            else if !present && [.stored, .valid, .savedOffline].contains(status) { status = .missing }
            else if present && status == .missing { status = .stored }
        }
    }

    private var note: (text: String, isError: Bool)? {
        if removalFailed { return ("Couldn’t remove the key. Check Keychain Access and try again.", true) }
        switch status {
        case .invalid:
            if !key.isEmpty, let problem = APIKeyText.problem(APIKeyText.clean(key)) { return (problem, true) }
            let reason = rejection ?? "\(provider.displayName) didn’t accept that key."
            return (reason + (hasStoredKey ? " Your saved key is unchanged." : ""), true)
        case .saveFailed:
            return ("Couldn’t save the key to your Keychain. Try again.", true)
        case .savedOffline:
            return ("Key saved. We couldn’t verify it. Your first dictation will try it.", false)
        case .valid where provider == .gemini || provider == .openRouter:
            return ("Key checked and saved. This check doesn’t test billing or access to the model.", false)
        case .missing where KeychainStore.isSavedKeyUnreadable(account):
            return ("\(AppIdentity.displayName) can't read the key an earlier version saved. Paste it again.", false)
        default:
            return nil
        }
    }

    private func resetStatus() {
        rejection = nil
        checkedVersion = nil
        status = KeychainStore.hasKey(account) ? .stored : .missing
    }

    private func cancelCheck() {
        validation?.cancel()
        validation = nil
        if status == .validating { resetStatus() }
    }

    private func saveAndValidate() {
        guard status != .validating, settings.chosenProvider == provider else { return }
        removalFailed = false
        checkedVersion = nil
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
        let pending = ProviderKeyCheck(chosen, account: account)
        validation = Task {
            defer { pending.finish() }
            guard !Task.isCancelled else { return }
            guard pending.isCurrent else {
                resetStatus()
                return
            }
            let check = await pending.validate(candidate, microsoftResource: resource)
            guard !Task.isCancelled else { return }
            guard pending.isCurrent, chosen == SettingsStore().onboardingProvider,
                  chosen != .microsoft || resource.trimmingCharacters(in: .whitespacesAndNewlines) == SettingsStore().microsoftResource else {
                key = ""
                resetStatus()
                return
            }
            let outcome: KeyStatus
            switch check {
            case .valid, .unreachable:
                let saved = KeychainStore.saveAPIKey(candidate, account: account)
                if saved { checkedVersion = KeychainStore.credentialVersion(for: account) }
                outcome = !saved ? .saveFailed : check == .valid ? .valid : .savedOffline
            case .rejected(let detail):
                rejection = pending.rejection(detail)
                outcome = .invalid
            }
            if outcome != .invalid && outcome != .saveFailed, key == typed { key = "" }
            status = outcome
        }
    }
}

private struct GeminiKeySection: View {
    var body: some View {
        Section {
            ProviderKeyRows(provider: .gemini, account: .gemini)
        } header: {
            Text("Gemini API key")
        } footer: {
            Text("Your Mac’s Keychain stores the key. Key checks go to \(ObservableSettings.shared.geminiConfig.destination).")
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
    @State private var geminiLiveModel = SettingsStore().geminiLiveModelOverride ?? ""
    @State private var appliedEndpoint = SettingsStore().endpointOverride
    @State private var appliedTranscribeModel = SettingsStore().transcribeModelOverride
    @State private var appliedGeminiLiveModel = SettingsStore().geminiLiveModelOverride

    private enum OverrideField: Hashable { case endpoint, transcribeModel, geminiLiveModel }
    @FocusState private var focusedOverride: OverrideField?

    private var endpointProblem: String? { GeminiConfig.endpointOverrideProblem(endpoint) }
    private var transcribeModelProblem: String? { GeminiConfig.modelOverrideProblem(transcribeModel) }
    private var geminiLiveModelProblem: String? { GeminiConfig.modelOverrideProblem(geminiLiveModel) }
    private var provider: SettingsStore.TranscriptionProvider { settings.transcriptionProvider }

    private static func normalized(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private var overridesPending: Bool {
        Self.normalized(endpoint) != appliedEndpoint
            || Self.normalized(transcribeModel) != appliedTranscribeModel
            || Self.normalized(geminiLiveModel) != appliedGeminiLiveModel
    }

    var body: some View {
        Form {
            if settings.selectedProvider == nil {
                Section { CaptionText("Select a service in Transcription to configure its models.") }
            } else if provider != .gemini && !provider.isOnDevice {
                ServiceModelSection(provider: provider).id(provider)
            }

            if settings.selectedProvider == .gemini {
                Section {
                    overrideField("Endpoint", text: $endpoint, prompt: Self.defaultConfig.endpoint.absoluteString,
                                  field: .endpoint, problem: endpointProblem, applied: appliedEndpoint)
                    overrideField("Transcription model", text: $transcribeModel, prompt: Self.defaultConfig.transcribeModel,
                                  field: .transcribeModel, problem: transcribeModelProblem, applied: appliedTranscribeModel)
                    overrideField("Live model", text: $geminiLiveModel, prompt: LiveSetup.defaultModel,
                                  field: .geminiLiveModel, problem: geminiLiveModelProblem, applied: appliedGeminiLiveModel)
                    HStack {
                        if overridesPending { CaptionText("Not applied yet") }
                        Spacer()
                        Button("Apply", action: applyOverrides).disabled(!overridesPending)
                    }
                } header: {
                    Text("Gemini")
                } footer: {
                    Text("The endpoint receives your key and audio for both uploads and Live transcription. Only use a gateway you trust. Leave blank for Google’s defaults.")
                }
                .onChange(of: focusedOverride) { previous, _ in
                    if previous != nil { applyOverrides() }
                }
            }

            Section {
                HStack {
                    Button("Run Setup…", action: onRunSetup)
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
        if geminiLiveModelProblem == nil, Self.normalized(geminiLiveModel) != appliedGeminiLiveModel {
            appliedGeminiLiveModel = Self.normalized(geminiLiveModel)
            rawSettings.setGeminiLiveModelOverride(appliedGeminiLiveModel)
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
                CaptionText(normalized == applied ? "Saved model. \(problem)" : "Not applied. \(problem)", isError: true)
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
            return "Enter a synchronous transcription model as vendor/model. Leave blank for \(ProviderServices.defaultModel(for: provider)). Batch-only models can’t transcribe a dictation."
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
    @State private var appleResolvedTag: String?
    @State private var appleChecked = false
    @State private var appleRevision = 0
    @State private var browseLocal: Bool?
    @State private var choosingTinyASR = false
    @State private var selectionFailed = false
    private let appleAvailable = AppleSpeech.isAvailable
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var showsLocal: Bool { browseLocal ?? settings.chosenProvider?.isOnDevice ?? true }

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
            Section {
                HStack {
                    Picker("Transcription", selection: Binding(get: { showsLocal }, set: { browseLocal = $0 })) {
                        Text("On this Mac").tag(true)
                        Text("Cloud service").tag(false)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                    Spacer()
                    if let chosen = settings.chosenProvider {
                        Text("Selected · \(chosen.displayName)").jotFont(.body)
                    }
                }
            } footer: {
                if selectionFailed {
                    CaptionText("Couldn’t save your selection. Choose a service again.", isError: true)
                } else if settings.selectedProvider == nil {
                    CaptionText("Your saved service isn’t available. Select a service below to resume dictation.", isError: true)
                } else if settings.chosenProvider?.isOnDevice != showsLocal && !choosingTinyASR {
                    Text("Select a service below to use it for dictation.")
                }
            }
            if !showsLocal, let chosen = settings.chosenProvider, !chosen.isOnDevice {
                if chosen == .gemini { GeminiKeySection() } else { setupSection }
            }
            serviceGroup(showsLocal ? "On this Mac" : "Cloud services",
                         Provider.offered.filter { $0.isOnDevice == showsLocal })
            if showsLocal, choosingTinyASR {
                Section {
                    TinyASRSetup(selection: nil) { select(.tinyASR, choice: $0) }
                    Button("Cancel") { choosingTinyASR = false }
                } header: {
                    Text("Set up TinyASR")
                } footer: {
                    if let chosen = settings.chosenProvider {
                        Text("\(chosen.displayName) stays selected until you choose a language.")
                    }
                }
            } else if showsLocal, settings.chosenProvider?.isOnDevice == true {
                setupSection
            }
            if let chosen = settings.chosenProvider, chosen != .tinyASR, !choosingTinyASR {
                SpokenLanguagesSection(settings: settings)
            }
        }
        .onChange(of: showsLocal) { choosingTinyASR = false }
        .onChange(of: settings.chosenProvider) { _, _ in
            choosingTinyASR = false
            browseLocal = nil
            resource = rawSettings.microsoftResource
            deployment = rawSettings.microsoftStreamingDeployment
        }
        .task { parakeetPreparing = await ParakeetModel.isPreparing() }
        .task(id: appleRevision) { await refreshAppleSpeech() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            appleRevision += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .parakeetReadinessDidChange).receive(on: RunLoop.main)) { note in
            parakeetPreparing = note.object as? ParakeetModel.Readiness == .preparing
        }
        .onReceive(NotificationCenter.default.publisher(for: .gtSettingDidChange).receive(on: RunLoop.main)) { note in
            switch note.object as? String {
            case "appleSpeechLocale", "appleSpeechInstalled": appleRevision += 1
            case "microsoftResource", "microsoftResourceReady": resource = rawSettings.microsoftResource
            case "microsoftStreamingDeployment": deployment = rawSettings.microsoftStreamingDeployment
            default: break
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
            } else if provider == .tinyASR {
                TinyASRSetup(selection: settings.tinyASRSelection) { select(.tinyASR, choice: $0) }
                if TinyASRRuntime.isAvailable { idleUnloadRows }
            } else if let account = provider.keychainAccount {
                if provider == .microsoft { microsoftRows }
                if provider == .openRouter { OpenRouterModelPicker(model: $settings.openRouterModel) }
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
                        selected: option == settings.chosenProvider,
                        ready: option.modelProblem == nil && settings.isProviderReady(option, appleSpeechReady: appleSpeechReady),
                        blocker: blocker(for: option),
                        preparing: (option == .parakeet && parakeetPreparing)
                            || (option == .appleSpeech && downloads.isRunning(.appleSpeech))
                    ) {
                        select(option, choice: settings.tinyASRSelection)
                    }
                }
            }
            .padding(.vertical, JotUI.Spacing.xxs)
        } header: {
            Text(title)
        } footer: {
            if !choosingTinyASR, let chosen = settings.chosenProvider, options.contains(chosen) { Text(footer) }
        }
    }

    private func select(_ option: Provider, choice: TinyASRSelection?) {
        withAnimation(reduceMotion ? JotMotion.reducedMotion : JotMotion.fastEffects) {
            if option == .tinyASR, choice == nil {
                choosingTinyASR = settings.chosenProvider != .tinyASR
                selectionFailed = false
                return
            }
            choosingTinyASR = false
            selectionFailed = !settings.selectProvider(option, tinyASR: choice)
        }
    }

    private func blocker(for option: Provider) -> String {
        switch option {
        case .parakeet: "Not downloaded"
        case .appleSpeech: !appleAvailable ? "Unavailable" : appleChecked ? "Choose language" : "Checking…"
        case .microsoft where settings.hasKey(.microsoft): "Check resource"
        case .openRouter where settings.hasKey(.openRouter): "Check model"
        case .gguf: !TranscribeNative.isAvailable ? "Not in this build" : (settings.ggufModelID == nil ? "No model chosen" : "Not downloaded")
        case .tinyASR: !TinyASRRuntime.isAvailable ? "Not in this build" : (settings.tinyASRSelection == nil ? "Choose language" : "Not downloaded")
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
        guard provider == .microsoft else { return }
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
                    ? "Frees memory when the model is idle. The next dictation reloads it."
                    : "The model stays loaded between dictations.")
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
                Text("This Mac’s language").tag(String?.none)
                ForEach(appleLocales, id: \.identifier) { locale in
                    let tag = locale.identifier(.bcp47)
                    let name = locale.localizedString(forIdentifier: locale.identifier) ?? tag
                    Text(appleInstalled.contains(tag) ? name : "\(name) — not downloaded")
                        .tag(String?.some(tag))
                }
            }
            .disabled(!appleChecked || downloads.isRunning(.appleSpeech))
            .onChange(of: appleLanguageTag) { _, chosen in
                downloads.clearFailure(.appleSpeech)
                guard chosen != rawSettings.appleSpeechLocale?.identifier(.bcp47) else { return }
                appleChecked = false
                rawSettings.setAppleSpeechLocale(chosen.map(Locale.init(identifier:)))
            }
            CaptionText("macOS manages the language files and shares them with Dictation.")
            HStack {
                if downloads.isRunning(.appleSpeech) {
                    if downloads.progress(.appleSpeech) != nil {
                        downloadBar(.appleSpeech)
                    } else {
                        ProgressView().controlSize(.small)
                        CaptionText("Asking macOS for the language files…")
                        Spacer()
                    }
                } else if !appleChecked {
                    ProgressView().controlSize(.small)
                    CaptionText("Checking the language on this Mac…")
                    Spacer()
                } else if appleSpeechReady {
                    Label("Language ready on this Mac", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(JotUI.Colors.success)
                    Spacer()
                } else if appleResolvedTag == nil {
                    CaptionText("Apple Speech doesn’t support this language. Choose another above.", isError: true)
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
        guard appleChecked, let target = appleResolvedTag else { return false }
        return appleInstalled.contains(target)
    }

    // SwiftUI task(id:) cancels a stale query (Apple, 2026-12-30). A language
    // change in setup must never be written back by an earlier Settings query.
    private func refreshAppleSpeech() async {
        guard appleAvailable else { return }
        let choice = rawSettings.appleSpeechLocale
        let requested = choice ?? .current
        let supported = await AppleSpeech.supportedLocales()
        let resolved = await AppleSpeech.resolvedLocale(for: requested)
        let installed = await AppleSpeech.installedLocales()
        guard !Task.isCancelled, choice == rawSettings.appleSpeechLocale else { return }
        appleLocales = supported.sorted {
            ($0.localizedString(forIdentifier: $0.identifier) ?? $0.identifier)
                < ($1.localizedString(forIdentifier: $1.identifier) ?? $1.identifier)
        }
        appleInstalled = Set(installed.map { $0.identifier(.bcp47) })
        appleResolvedTag = resolved?.identifier(.bcp47)
        appleLanguageTag = choice?.identifier(.bcp47)
        appleChecked = true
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
            return "Your recordings, key and language hints go to \(settings.geminiConfig.destination)."
        case .parakeet:
            return "Parakeet runs entirely on this Mac's Neural Engine — after the one-time download from Hugging Face, your recordings never leave it. Your Dictionary always corrects spellings afterwards, and with \"Let the Dictionary guide the model\" on it also guides the model while it transcribes." + Self.sharedNote(provider)
        case .appleSpeech:
            return "Apple Speech uses your Dictionary on this Mac. No API key needed." + Self.sharedNote(provider)
        case .gguf:
            return "A model you choose, running on this Mac's GPU after a one-time download from Hugging Face — for the languages Parakeet doesn't cover. Your recordings never leave the Mac, and your Dictionary guides the model while it transcribes." + Self.sharedNote(provider)
        case .tinyASR:
            return "TinyASR transcribes on this Mac after you finish speaking. The language you pick here applies only to TinyASR. No Telegram account or API key needed."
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
            return "OpenRouter forwards recordings to the provider serving your model. Your OpenRouter privacy settings determine which providers can receive them." + Self.sharedNote(provider)
        }
    }

    private static func sharedNote(_ provider: Provider) -> String {
        var notes: [String] = []
        if !provider.supportsSmart { notes.append("It transcribes word for word: Smart transcription isn't available.") }
        if !provider.supportsLive { notes.append("Live transcription isn't available.") }
        return notes.isEmpty ? "" : " " + notes.joined(separator: " ")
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
        case .tinyASR: ("character.bubble", JotUI.Colors.Tile.tinyASR, nil)
        }
    }

    var symbol: String { uiMeta.symbol }
    var tint: Color { uiMeta.tint }
    var keyPage: URL? { uiMeta.keyURL.flatMap(URL.init(string:)) }

    @MainActor var audioRecipient: String {
        self == .gemini ? ObservableSettings.shared.geminiConfig.destination : displayName
    }

    var modelProblem: String? {
        self == .openRouter ? SettingsStore.modelOverrideProblem(OpenRouter.model, for: self) : nil
    }
}

/// Only an explicit pick changes the binding. Refreshing the list must
/// preserve private models and even a saved batch-only pin.
struct OpenRouterModelPicker: View {
    @Binding var model: String
    @State private var catalog: [OpenRouter.CatalogModel] = []
    @State private var loading = true
    @State private var refresh = false

    var body: some View {
        Picker("Model", selection: $model) {
            ForEach(catalog) { entry in Text(entry.name).tag(entry.id) }
            if !catalog.contains(where: { $0.id == model }) { Text(model).tag(model).disabled(true) }
        }
        .disabled(catalog.isEmpty)
        .task(id: refresh) {
            loading = true
            let models = await OpenRouter.transcriptionModels()
            guard !Task.isCancelled else { return }
            catalog = models
            loading = false
        }
        if let problem = SettingsStore.modelOverrideProblem(model, for: .openRouter) {
            CaptionText("\(problem) Choose another model here or clear the override in Advanced.", isError: true)
        }
        HStack {
            CaptionText(caption)
            Spacer()
            if !loading, catalog.isEmpty { Button("Retry") { refresh.toggle() } }
            if let browse = URL(string: "https://openrouter.ai/models?output_modalities=transcription") {
                Link("Compare models", destination: browse).jotFont(.labelSmall)
            }
        }
    }

    private var caption: String {
        if loading { return "Loading OpenRouter's speech-to-text models…" }
        if catalog.isEmpty { return "Model list unavailable. Keeping \(model)." }
        return "Use Advanced for other synchronous transcription models."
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
        if preparing { return "Preparing…" }
        guard ready else { return blocker }
        return provider.isOnDevice ? "Ready" : "Key saved"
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
                        .foregroundStyle(selected ? JotUI.Colors.voice : JotUI.Colors.outlineVariant)
                        .accessibilityHidden(true)
                }
                HStack(spacing: JotUI.Spacing.xxs) {
                    ForEach(capabilities, id: \.self) {
                        PillChip(text: $0, background: JotUI.Colors.surfaceContainer)
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: JotUI.Spacing.xxs) {
                        Circle()
                            .fill(preparing ? JotUI.Colors.voice : ready ? JotUI.Colors.success : JotUI.Colors.outline)
                            .frame(width: JotUI.Onboarding.dotSize, height: JotUI.Onboarding.dotSize)
                        Text(readinessText)
                            .jotFont(.labelSmall)
                            .foregroundStyle(ready && !preparing ? JotUI.Colors.success : JotUI.Colors.onSurfaceVariant)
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
