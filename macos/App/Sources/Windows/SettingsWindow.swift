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
/// Your data (History, Dictionary) on top; app configuration below; About at
/// the foot. Each settings pane opens with a header saying what it is for.
@MainActor
final class MainWindowController: NSWindowController {
    private var hosting: NSHostingView<MainView>?
    private let model: MainWindowModel
    private var titleObserver: AnyCancellable?

    init(
        store: HistoryStore?,
        onRetry: @escaping (DictationRecord) -> Void,
        onCorrect: @escaping (DictationRecord, _ original: String, _ fixed: String) -> Void,
        onDeleteAllHistory: @escaping () -> Void
    ) {
        model = MainWindowModel()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: JotUI.Settings.windowWidth, height: JotUI.Settings.windowHeight),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = model.selection.title
        window.titlebarAppearsTransparent = true
        // The pane header names the pane; a second title in the bar above it
        // would only repeat it. The title is still set for the Window menu,
        // Mission Control and VoiceOver.
        window.titleVisibility = .hidden
        window.center()
        super.init(window: window)
        titleObserver = model.$selection.sink { [weak window] section in
            window?.title = section.title
        }
        window.contentView = NSHostingView(rootView: MainView(
            model: model,
            store: store,
            onRetry: onRetry,
            onCorrect: onCorrect,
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
    case general, dictation, transcription, privacy, advanced
    case about
    var id: String { rawValue }

    var title: String {
        switch self {
        case .history: return "History"
        case .dictionary: return "Dictionary"
        case .general: return "General"
        case .dictation: return "Dictation"
        case .transcription: return "Transcription"
        case .privacy: return "Privacy & Storage"
        case .advanced: return "Advanced"
        case .about: return "About"
        }
    }

    /// One line under the pane title: what the pane is for.
    var subtitle: String {
        switch self {
        case .history: return "Everything you've dictated."
        case .dictionary: return "Names and words to always get right."
        case .general: return "Your dictation key and how \(AppIdentity.displayName) starts."
        case .dictation: return "How your words are tidied up as you speak."
        case .transcription: return "Which service turns your voice into text, and its key."
        case .privacy: return "What stays on this Mac and what leaves it."
        case .advanced: return "Model overrides and fallbacks, for troubleshooting."
        case .about: return ""
        }
    }

    var icon: String {
        switch self {
        case .history: return "clock.fill"
        case .dictionary: return "character.book.closed.fill"
        case .general: return "gearshape.fill"
        case .dictation: return "mic.fill"
        case .transcription: return "waveform"
        case .privacy: return "hand.raised.fill"
        case .advanced: return "slider.horizontal.3"
        case .about: return "info.circle.fill"
        }
    }

    var tileColor: Color {
        switch self {
        case .history: return JotUI.Colors.Tile.history
        case .dictionary: return JotUI.Colors.Tile.dictionary
        case .general: return JotUI.Colors.Tile.general
        case .dictation: return JotUI.Colors.Tile.dictation
        case .transcription: return JotUI.Colors.Tile.transcription
        case .privacy: return JotUI.Colors.Tile.privacy
        case .advanced: return JotUI.Colors.Tile.advanced
        case .about: return JotUI.Colors.Tile.about
        }
    }

    static let dataSections: [MainSection] = [.history, .dictionary]
    static let settingsSections: [MainSection] = [.general, .dictation, .transcription, .privacy, .advanced]
}

@MainActor
final class MainWindowModel: ObservableObject {
    @Published var selection: MainSection = .history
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
    @ObservedObject var model: MainWindowModel
    let store: HistoryStore?
    let onRetry: (DictationRecord) -> Void
    let onCorrect: (DictationRecord, _ original: String, _ fixed: String) -> Void
    let onDeleteAllHistory: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detail
        }
        .frame(minWidth: JotUI.Settings.windowWidth, minHeight: JotUI.Settings.windowHeight)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: JotUI.Settings.lineGap) {
            HStack(spacing: JotUI.Spacing.xs) {
                if let icon = AboutPane.appIcon {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: JotUI.Settings.sidebarAppIcon, height: JotUI.Settings.sidebarAppIcon)
                        .accessibilityHidden(true)
                }
                Text(AppIdentity.displayName)
                    .font(JotUI.TypeScale.title())
            }
            .padding(.horizontal, JotUI.Spacing.xs)
            .padding(.top, JotUI.Spacing.l)
            .padding(.bottom, JotUI.Spacing.xs)

            sidebarGroup("Library")
            ForEach(MainSection.dataSections) { row($0) }
            sidebarGroup("Settings")
            ForEach(MainSection.settingsSections) { row($0) }
            Spacer()
            row(.about)
                .padding(.bottom, JotUI.Spacing.s)
        }
        .padding(.horizontal, JotUI.Spacing.xs)
        .frame(width: JotUI.Settings.sidebarWidth)
        .background(.thickMaterial)
    }

    private func sidebarGroup(_ title: String) -> some View {
        Text(title)
            .font(JotUI.TypeScale.labelSmall())
            .foregroundStyle(.secondary)
            .padding(.horizontal, JotUI.Spacing.xs)
            .padding(.top, JotUI.Spacing.s)
            .padding(.bottom, JotUI.Spacing.xxs)
    }

    private func row(_ section: MainSection) -> some View {
        SidebarRow(section: section, selected: model.selection == section) {
            model.selection = section
        }
    }

    @ViewBuilder
    private var detail: some View {
        Group {
            switch model.selection {
            case .history:
                if let store {
                    HistoryPane(store: store, onRetry: onRetry, onCorrect: onCorrect)
                } else {
                    ContentUnavailableView("History unavailable", systemImage: "clock.badge.exclamationmark")
                }
            case .dictionary:
                DictionaryView()
            case .general:
                SettingsPage(section: .general) { GeneralPane() }
            case .dictation:
                SettingsPage(section: .dictation) { DictationPane() }
            case .transcription:
                SettingsPage(section: .transcription) { TranscriptionPane() }
            case .privacy:
                SettingsPage(section: .privacy) { PrivacyPane(onDeleteAllHistory: onDeleteAllHistory) }
            case .advanced:
                SettingsPage(section: .advanced) { AdvancedPane() }
            case .about:
                AboutPane()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// A settings pane under its header: tile, title, and what the pane is for.
private struct SettingsPage<Content: View>: View {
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
                        .font(JotUI.TypeScale.headline())
                        .foregroundStyle(JotUI.Colors.onSurface)
                    Text(section.subtitle)
                        .font(JotUI.TypeScale.body())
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

private struct SidebarRow: View {
    let section: MainSection
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: JotUI.Spacing.xs) {
                IconTile(symbol: section.icon, color: section.tileColor)
                Text(section.title)
                    .font(JotUI.TypeScale.body())
                    .foregroundStyle(selected ? JotUI.Colors.onPrimaryContainer : JotUI.Colors.onSurface)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, JotUI.Spacing.xs)
            .padding(.vertical, JotUI.Spacing.xxs)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: JotUI.Radius.small, style: .continuous)
                    .fill(selected ? JotUI.Colors.primaryContainer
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
    @State private var checksForUpdates = AppUpdater.shared?.checksOnSchedule ?? false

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

            // A build from source has no updater, and so no row for one.
            if let updater = AppUpdater.shared {
                Section {
                    Toggle("Check for updates automatically", isOn: $checksForUpdates)
                        .onChange(of: checksForUpdates) { _, enabled in
                            guard enabled != updater.checksOnSchedule else { return }
                            updater.checksOnSchedule = enabled
                        }
                    Button("Check Now") { updater.checkNow() }
                        .disabled(!updater.canCheck)
                } footer: {
                    Text("Off by default. On, \(AppIdentity.displayName) asks \(UpdateFeed.current?.url.host ?? "its update server") once a day whether there is a newer version, and tells you before installing one. The request carries the app's version and nothing about you or what you dictate.")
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
    @State private var checksPastes = SettingsStore().pasteWaitsForRead
    @State private var submits = SettingsStore().submitsAfterInsert
    @State private var speechGate = SettingsStore().speechGate
    @State private var speechGateInstalled = SileroSpeechDetector.isInstalled
    @State private var speechGateDownloading = false
    @State private var speechGateDownloadProgress: Double = 0
    @State private var speechGateError: String?
    @State private var liveTranscription = SettingsStore().liveTranscription
    @State private var learnFromEdits = SettingsStore().learnFromEdits
    @State private var useScreenContext = SettingsStore().useScreenContext
    @State private var provider = SettingsStore().transcriptionProvider
    /// Tone matching runs on Gemini unless the user moves it to this Mac, so
    /// without that key the switch would be a silent no-op.
    @State private var hasGeminiKey = KeychainStore.hasAPIKey
    @State private var toneModel = SettingsStore().toneModel
    @State private var onDeviceToneReady = AppleIntelligenceRewriter().isAvailable

    /// Gemini's own transcripts are tidied by Gemini: the text is already
    /// there, and its pass is the faster and better of the two.
    private var toneOnThisMac: Bool { provider != .gemini && toneModel == .onDevice }
    private var toneAvailable: Bool { toneOnThisMac ? onDeviceToneReady : hasGeminiKey }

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

            // The one switch that can decide a recording holds nothing worth
            // sending, so it is a plain switch in plain sight rather than an
            // Advanced one: if it ever drops something you said, this is the
            // control you need to find in a hurry. Never auto-downloaded: the
            // model is only fetched from huggingface.co when the user asks.
            Section {
                Toggle(
                    "Skip recordings with no speech",
                    isOn: speechGateInstalled ? $speechGate : .constant(false)
                )
                .onChange(of: speechGate) { _, enabled in settings.setSpeechGate(enabled) }
                .disabled(!speechGateInstalled)

                if !speechGateInstalled {
                    HStack {
                        if speechGateDownloading {
                            ProgressView(value: speechGateDownloadProgress)
                                .progressViewStyle(.linear)
                        } else {
                            Button("Download speech detector (~1.2 MB)") {
                                startSpeechDetectorDownload()
                            }
                        }
                    }
                    if let speechGateError {
                        Text(speechGateError)
                            .font(JotUI.TypeScale.labelSmall())
                            .foregroundStyle(JotUI.Colors.error)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } footer: {
                if speechGateInstalled {
                    Text("Listens to the finished recording on this Mac — nothing is sent — and drops one with no speech in it. Every transcription model writes something for silence: a \"Thank you.\", a subtitle credit, a repeated phrase. Turn it off if a dictation of yours is ever dropped as silent; everything else works the same either way.")
                } else {
                    Text("Listens on this Mac for whether anyone spoke, so no service invents words for silence. Needs a one-time download (~1.2 MB) from huggingface.co — nothing is downloaded until you click Download.")
                }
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
                    Text("\(provider.displayName) transcribes word for word — it has no smart mode. Tone matching below can still tidy the text, with a Gemini key or on this Mac.")
                } else {
                    Text("Removes filler words and applies self-corrections (\"at 2 — actually 3\") as it transcribes. Off = word for word — unless tone matching below is on, which rewrites either way.")
                }
            }

            Section {
                Toggle("Learn words from your edits", isOn: $learnFromEdits)
                    .onChange(of: learnFromEdits) { _, enabled in settings.setLearnFromEdits(enabled) }
                Toggle("Use words on screen", isOn: $useScreenContext)
                    .onChange(of: useScreenContext) { _, enabled in settings.setUseScreenContext(enabled) }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Fix a name \(AppIdentity.displayName) got wrong and it's added to your Dictionary. \(AppIdentity.displayName) re-reads only the words it just typed, about 10 seconds later — on this Mac, never sent anywhere. In apps it can't re-read, like terminals, fix the text in History instead.")
                    Text("Words on screen picks up to 30 names and terms from the window you're dictating into — file names, project names — and sends them with that dictation to your transcription service (and tone matching, if on), so they're spelled right. Never from password fields; never secrets, links, bare domains or email addresses. Off by default.")
                    if provider == .parakeet {
                        Text("Parakeet uses your Dictionary only and ignores words on screen (they still ride in tone matching if that's on).")
                    }
                }
            }

            Section {
                Toggle("Match tone to the app you're in", isOn: toneAvailable ? $cleanupPass : .constant(false))
                    .onChange(of: cleanupPass) { _, enabled in
                        guard enabled != settings.smartCleanupPassEnabled else { return }
                        settings.setSmartCleanupPass(enabled)
                    }
                    .disabled(!toneAvailable)
                // Offered only where there is a choice to make; kept on show
                // once made, so "This Mac" can be undone if the model goes away.
                if provider != .gemini, onDeviceToneReady || toneModel == .onDevice {
                    Picker("Tone matching runs on", selection: $toneModel) {
                        Text("Gemini").tag(SettingsStore.ToneModel.gemini)
                        Text("This Mac").tag(SettingsStore.ToneModel.onDevice)
                    }
                    .onChange(of: toneModel) { _, model in
                        guard model != settings.toneModel else { return }
                        settings.setToneModel(model)
                    }
                }
                Toggle("Better hearing in loud rooms", isOn: $noiseHandling)
                    .onChange(of: noiseHandling) { _, enabled in
                        settings.setExperimentalNoiseHandling(enabled)
                    }
                Toggle("Check that pasted text was taken", isOn: $checksPastes)
                    .onChange(of: checksPastes) { _, enabled in
                        settings.setPasteWaitsForRead(enabled)
                    }
                Toggle("Press Return after inserting", isOn: $submits)
                    .onChange(of: submits) { _, enabled in
                        settings.setSubmitsAfterInsert(enabled)
                    }
                Toggle("Live transcription", isOn: liveAvailable ? $liveTranscription : .constant(false))
                    .onChange(of: liveTranscription) { _, enabled in
                        settings.setLiveTranscription(enabled)
                        // Switching it on is an explicit "try again" — clear the
                        // streak that suppressed it, but keep the history so the
                        // footer still tells the truth about how it has gone.
                        if enabled { LiveStats(provider: provider).clearStreak() }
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
                    if toneOnThisMac, !onDeviceToneReady {
                        Text("Tone matching on this Mac needs Apple Intelligence — turn it on in System Settings, and give macOS time to download its model.")
                    } else if !toneAvailable {
                        Text("Tone matching needs a Gemini key — add one in Settings → Transcription. It works with every service.")
                    }
                    if !provider.supportsLive {
                        Text("\(provider.displayName) has no streaming here, so Live transcription is off while it transcribes.")
                    } else if provider == .gemini, settings.usesLegacyTranscribeEndpoint {
                        Text("Live transcription is unavailable while the legacy transcription endpoint is on in Advanced.")
                    }
                    Text("Tone runs a second model over the transcript so email reads like email and chat like chat — it adds about half a second and sends the transcript text once more. On this Mac it runs on Apple Intelligence instead: nothing is sent and no key is needed, but it takes a second or two, misses more spoken corrections than Gemini does, and leaves dictations over about 100 words as they are. Loud rooms judges your voice against the actual room noise instead of a fixed level. Live streams your voice as you speak instead of uploading at the end — if the connection stumbles it quietly falls back to the normal upload, so nothing is ever lost. Checking pastes watches the clipboard when your words have to be pasted: if no app takes them within a second they stay there, with a note to press ⌘V, where the paste used to be counted as done. Pressing Return sends a chat message or a prompt for you: only in the app you began dictating in, and only once \(AppIdentity.displayName) has seen the words arrive, so it checks pastes too. All off by default.")
                    if liveAvailable {
                        let liveStats = LiveStats(provider: provider)
                        // Live failing is invisible by design — it just looks like
                        // a slower dictation — so without this the question "is it
                        // actually working?" has no answer.
                        if let summary = liveStats.summary {
                            Text(summary)
                        }
                        // Paused live still shows its toggle as on; say why
                        // dictations are uploading, and when it tries again.
                        if liveTranscription, let paused = liveStats.pauseNotice {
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
            if note.object as? String == "useScreenContext" {
                useScreenContext = settings.useScreenContext
            }
            if note.object as? String == "speechGateModel" {
                speechGateInstalled = SileroSpeechDetector.isInstalled
            }
            // Auto-degrade flips this one off after three gate trips, so a stale
            // ON toggle would make the user's next tap a silent no-op.
            if note.object as? String == "smartCleanupPass" {
                cleanupPass = settings.smartCleanupPassEnabled
            }
            if note.object as? String == "apiKey" {
                hasGeminiKey = KeychainStore.hasAPIKey
            }
            if note.object as? String == "toneModel" {
                toneModel = settings.toneModel
            }
            // jot://set drives this headlessly in DEBUG — the pane must not show
            // a stale toggle after the flag moved underneath it.
            if note.object as? String == "experimentalNoiseHandling" {
                noiseHandling = settings.experimentalNoiseHandling
            }
            if note.object as? String == "pasteWaitsForRead" {
                checksPastes = settings.pasteWaitsForRead
            }
            if note.object as? String == "submitsAfterInsert" {
                submits = settings.submitsAfterInsert
            }
        }
        // Apple Intelligence is switched on in System Settings, so the answer
        // can have changed by the time this pane is looked at again.
        .onAppear {
            onDeviceToneReady = AppleIntelligenceRewriter().isAvailable
            speechGateInstalled = SileroSpeechDetector.isInstalled
        }
    }

    private func startSpeechDetectorDownload() {
        speechGateError = nil
        speechGateDownloading = true
        speechGateDownloadProgress = 0
        Task {
            do {
                try await SileroSpeechDetector.download { fraction in
                    Task { @MainActor in speechGateDownloadProgress = fraction }
                }
                await MainActor.run {
                    speechGateDownloading = false
                    speechGateInstalled = SileroSpeechDetector.isInstalled
                }
            } catch {
                await MainActor.run {
                    speechGateDownloading = false
                    speechGateError = "The speech detector didn't download: \(error.localizedDescription)"
                }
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
    @State private var confirmingKeyRemoval = false
    @State private var provider = SettingsStore().transcriptionProvider
    @State private var cleanupPass = SettingsStore().smartCleanupPassEnabled
    @State private var toneModel = SettingsStore().toneModel
    @State private var useScreenContext = SettingsStore().useScreenContext
    @State private var hasGeminiKey = KeychainStore.hasAPIKey

    private var toneUsesGemini: Bool {
        cleanupPass && (provider == .gemini || (toneModel == .gemini && hasGeminiKey))
    }

    private var toneUsesOnDevice: Bool {
        cleanupPass && provider != .gemini && toneModel == .onDevice
    }

    /// Where recordings go with the service picked in Transcription.
    private var audioDestination: String {
        switch provider {
        case .gemini: return "Sent to Google's Gemini API with your key"
        case .meta: return "Sent to Meta (api.meta.ai) with your key"
        case .microsoft: return "Sent to your Azure Speech resource with your key"
        case .elevenLabs: return "Sent to ElevenLabs (api.elevenlabs.io) with your key"
        case .openAI: return "Sent to OpenAI (api.openai.com) with your key"
        case .xai: return "Sent to xAI (api.x.ai) with your key"
        case .openRouter: return "Sent to OpenRouter (openrouter.ai) with your key, and on to the company serving the model"
        case .parakeet, .appleSpeech, .gguf: return "Never leaves — transcribed on this Mac"
        }
    }

    private var transcriptDestination: String {
        if toneUsesGemini {
            return "Sent to Google (Gemini), once, for tone matching"
        }
        if toneUsesOnDevice {
            return "Never leaves — tone matching runs on Apple Intelligence on this Mac"
        }
        return "Never leaves this Mac"
    }

    private var dictionaryDestination: String {
        if !provider.isOnDevice {
            return "Sent with the audio, so names are spelled right as you speak"
        }
        if toneUsesGemini {
            return "Sent to Google (Gemini) for tone matching; applied on this Mac otherwise"
        }
        return "Never leave — applied on this Mac"
    }

    private var screenTermsDestination: String {
        guard useScreenContext else { return "Off — nothing from your windows is read" }
        if !provider.isOnDevice || toneUsesGemini {
            return "Up to 30 names/terms from the active window sent per dictation (secrets and links scrubbed)"
        }
        return "Up to 30 names/terms from the active window — used on this Mac only"
    }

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
                LabeledContent("Audio") { Text(audioDestination) }
                LabeledContent("Transcript text") { Text(transcriptDestination) }
                LabeledContent("Dictionary terms") { Text(dictionaryDestination) }
                LabeledContent("Words on screen") { Text(screenTermsDestination) }
                LabeledContent("Everything else") { Text("Never leaves this Mac") }
            } header: {
                Text("What leaves your Mac")
            } footer: {
                Text(provider.isOnDevice
                     ? (toneUsesGemini
                        ? "No middleman server, no account, no analytics, no screenshots, no keystroke logging. Recordings stay on this Mac; only tone matching talks to Google (Gemini) with your key."
                        : "No middleman server, no account, no analytics, no screenshots, no keystroke logging. Everything runs on this Mac, so \(AppIdentity.displayName) needs no network at all for dictation.")
                     : "No middleman server, no account, no analytics, no screenshots, no keystroke logging. \(AppIdentity.displayName) talks only to the service you picked in Transcription, with your own key.")
            }

            Section {
                Button("Remove All API Keys…", role: .destructive) {
                    confirmingKeyRemoval = true
                }
                .confirmationDialog(
                    "Remove every saved API key from your Keychain? Cloud services stop working until you add a key again.",
                    isPresented: $confirmingKeyRemoval
                ) {
                    Button("Remove All Keys", role: .destructive) {
                        for account in KeychainStore.Account.allCases {
                            KeychainStore.deleteAPIKey(account: account, notify: true)
                        }
                    }
                }
                Button("Delete All History…", role: .destructive) {
                    confirmingDelete = true
                }
                .confirmationDialog(
                    "Delete all dictation history? Audio, transcripts, and auto-learn memory (including undone words) will be removed from this Mac. Your Dictionary stays.",
                    isPresented: $confirmingDelete
                ) {
                    Button("Delete Everything", role: .destructive) { onDeleteAllHistory() }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .gtSettingDidChange).receive(on: RunLoop.main)) { note in
            switch note.object as? String {
            case "transcriptionProvider": provider = settings.transcriptionProvider
            case "smartCleanupPass": cleanupPass = settings.smartCleanupPassEnabled
            case "toneModel": toneModel = settings.toneModel
            case "useScreenContext": useScreenContext = settings.useScreenContext
            case "apiKey": hasGeminiKey = KeychainStore.hasAPIKey
            default: break
            }
        }
    }
}

// MARK: - Transcription

/// Where an API key stands, as the Settings rows show it.
enum KeyStatus { case missing, stored, validating, valid, invalid, saveFailed, savedOffline }

/// Which service transcribes — the service cards and that service's setup —
/// then the Gemini key, which also carries tone matching for every service.
struct TranscriptionPane: View {
    var body: some View {
        Form {
            TranscriptionServiceSection()
            GeminiKeySection()
        }
    }
}

struct GeminiKeySection: View {
    private let settings = SettingsStore()
    @State private var apiKey = ""
    @State private var keyStatus: KeyStatus = KeychainStore.hasAPIKey ? .stored : .missing
    @State private var provider = SettingsStore().transcriptionProvider

    private var hasStoredKey: Bool { keyStatus == .stored || keyStatus == .valid || keyStatus == .savedOffline }

    var body: some View {
        Section {
            HStack {
                SecureField("API key", text: $apiKey,
                            prompt: Text(hasStoredKey ? "••••••••  (stored in Keychain)" : "Paste your key"))
                    .font(JotUI.TypeScale.code)
                keyStatusBadge
            }
            if keyStatus == .invalid, let problem = APIKeyText.problem(APIKeyText.clean(apiKey)), !apiKey.isEmpty {
                Text(problem)
                    .font(JotUI.TypeScale.labelSmall())
                    .foregroundStyle(JotUI.Colors.error)
            } else if keyStatus == .invalid, KeychainStore.hasAPIKey {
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
                Text("Couldn't check it just now — key saved; it'll be checked on your first dictation.")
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
            Text(provider == .gemini ? "Gemini API key" : "Gemini API key — tone matching")
        } footer: {
            Text(provider == .gemini
                 ? "Stored in your Mac's Keychain and only ever sent to Google."
                 : "Optional while \(provider.displayName) transcribes: Gemini is then used only to match tone to the app you're in. Stored in your Mac's Keychain and only ever sent to Google.")
        }
        // Key saved elsewhere (onboarding, dev-file migration) while this pane is
        // open: refresh the badge — but never clobber in-flight feedback.
        .onReceive(NotificationCenter.default.publisher(for: .gtSettingDidChange).receive(on: RunLoop.main)) { note in
            if note.object as? String == "apiKey", keyStatus == .missing || keyStatus == .stored {
                keyStatus = KeychainStore.hasAPIKey ? .stored : .missing
            }
            if note.object as? String == "transcriptionProvider" {
                provider = settings.transcriptionProvider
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
        let key = APIKeyText.clean(apiKey)
        guard APIKeyText.problem(key) == nil else {
            keyStatus = .invalid
            return
        }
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

    private func removeKey() {
        KeychainStore.deleteAPIKey(notify: true)
        apiKey = ""
        keyStatus = .missing
    }
}

// MARK: - Advanced

struct AdvancedPane: View {
    private let settings = SettingsStore()
    /// Placeholders derive from the REAL defaults — a hardcoded string went
    /// stale the day the preview model was retired (dogfood).
    private static let defaultConfig = GeminiConfig()
    @State private var endpoint = SettingsStore().endpointOverride ?? ""
    @State private var transcribeModel = SettingsStore().transcribeModelOverride ?? ""
    @State private var cleanupModel = SettingsStore().cleanupModelOverride ?? ""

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
    @State private var provider = SettingsStore().transcriptionProvider

    var body: some View {
        Form {
            // Gemini has its own fields below. An on-device model has no
            // model name to send anywhere — `modelOverride` refuses to store
            // one — so the field was a control that changed nothing.
            if provider == .gemini || provider.isOnDevice {
                EmptyView()
            } else {
                ServiceModelSection(provider: provider).id(provider)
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
                // Gemini's transcription model matters only while Gemini
                // transcribes; tone matching uses the formatting model either way.
                if provider == .gemini {
                    TextField("Transcription model", text: $transcribeModel,
                              prompt: Text(Self.defaultConfig.transcribeModel))
                        .font(JotUI.TypeScale.code)
                        .focused($focusedOverride, equals: .transcribeModel)
                        .onSubmit { applyOverrides() }
                    if let transcribeModelProblem {
                        overrideProblemText(transcribeModelProblem, live: Self.normalized(transcribeModel) == appliedTranscribeModel)
                    }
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
                Text(provider == .gemini ? "Gemini" : "Gemini — tone matching")
            } footer: {
                Text(provider == .gemini
                     ? "Preview models get renamed — override here if a model 404s. The formatting model also runs tone matching. Leave blank for defaults; changes apply on Return, on leaving the field, or with Apply."
                     : "Tone matching runs on Gemini whichever service transcribes. Leave blank for defaults; changes apply on Return, on leaving the field, or with Apply.")
            }
            // Leaving a field commits it, like Return.
            .onChange(of: focusedOverride) { previous, _ in
                if previous != nil { applyOverrides() }
            }

            if provider == .gemini {
                Section {
                    Toggle("Use the previous transcription endpoint", isOn: $legacyEndpoint)
                        .onChange(of: legacyEndpoint) { _, enabled in
                            settings.setLegacyTranscribeEndpoint(enabled)
                        }
                } footer: {
                    Text("Gemini transcribes through its newer interactions endpoint, which is what makes Smart transcription possible. If it starts misbehaving, this switches back to the older one — transcription still works, but word for word, and Live is unavailable.")
                }
            }

            Section {
                HStack {
                    Button("Run Setup Again") { Self.openOwnURL("onboarding") }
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
        .onReceive(NotificationCenter.default.publisher(for: .gtSettingDidChange).receive(on: RunLoop.main)) { note in
            if note.object as? String == "transcriptionProvider" {
                provider = settings.transcriptionProvider
            }
        }
    }

    /// Opens one of this app's own URL commands (whatever its scheme is).
    private static func openOwnURL(_ command: String) {
        let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
        let scheme = (types?.first?["CFBundleURLSchemes"] as? [String])?.first ?? "jot"
        if let url = URL(string: "\(scheme)://\(command)") { NSWorkspace.shared.open(url) }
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
}

/// One cloud service's model override: pin a renamed or newer model without
/// waiting for an update. A draft until Return, leaving the field, or Apply —
/// and only when it is a plausible model name.
private struct ServiceModelSection: View {
    let provider: SettingsStore.TranscriptionProvider
    private let settings = SettingsStore()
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
                Text("\(problem) — not applied.")
                    .font(JotUI.TypeScale.labelSmall())
                    .foregroundStyle(JotUI.Colors.error)
            }
            HStack {
                if normalized != applied {
                    Text("Not applied yet")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Apply", action: apply)
                    .disabled(normalized == applied || problem != nil)
            }
        } header: {
            Text(provider.displayName)
        } footer: {
            Text(footer)
        }
        .onAppear {
            applied = settings.modelOverride(for: provider)
            draft = applied ?? ""
        }
        .onReceive(NotificationCenter.default.publisher(for: .gtSettingDidChange).receive(on: RunLoop.main)) { note in
            // The Transcription page's picker pins the same value.
            guard note.object as? String == SettingsStore.modelOverrideKey(provider), !focused else { return }
            applied = settings.modelOverride(for: provider)
            draft = applied ?? ""
        }
        .onChange(of: focused) { wasFocused, _ in
            if wasFocused { apply() }
        }
    }

    private var footer: String {
        var text = "Leave blank for \(ProviderServices.defaultModel(for: provider)). Pin another model here when \(provider.displayName) renames one or ships a newer one."
        if provider == .microsoft {
            text += " Live uses the streaming deployment set in Transcription."
        }
        if provider == .openRouter {
            text = "Leave blank for \(ProviderServices.defaultModel(for: provider)). Type any OpenRouter model as vendor/model — for one the picker in Transcription doesn't list yet."
        }
        return text
    }

    private func apply() {
        guard problem == nil, normalized != applied else { return }
        applied = normalized
        settings.setModelOverride(normalized, for: provider)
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
    @State private var status: KeyStatus = .missing
    /// Keys refused or not saved while another service was in front, each told
    /// once when its service comes back.
    @State private var failedKeys: [Provider: KeyStatus] = [:]
    @State private var resource = SettingsStore().microsoftResource
    @State private var deployment = SettingsStore().microsoftStreamingDeployment
    @State private var downloadProgress: Double?
    @State private var downloadFailed = false
    @State private var modelInstalled = ParakeetModel.isInstalled
    @State private var parakeetVariant = SettingsStore().parakeetVariant
    @State private var installedVariants: Set<ParakeetVariant> = []
    /// The model is being loaded — on its first load on this Mac, compiled
    /// for the Neural Engine, which can take minutes.
    @State private var parakeetPreparing = false
    /// Apple Speech: the locales it offers, which of those are on this Mac,
    /// and the one chosen (nil = follow the Mac's language). Read from the
    /// framework when the pane appears, so an empty list means "not asked
    /// yet", never "none".
    ///
    /// The choice is held as a BCP-47 tag, not a `Locale`, because every
    /// comparison here is between a locale the framework handed us and one
    /// rebuilt from what we stored — and those are never equal. `Locale`
    /// equality is identifier equality, the framework's identifiers use
    /// underscores (`en_IE`) and what we save is BCP-47 (`en-IE`), so a
    /// `Locale`-tagged picker came back with nothing selected after every
    /// reopen. The tag is what the engine already compares on.
    @State private var appleLocales: [Locale] = []
    @State private var appleInstalled: Set<String> = []
    @State private var appleLanguageTag: String?
    /// What "Follow the Mac's language" actually resolves to (BCP-47), or nil
    /// when macOS's current language has no Apple Speech model.
    @State private var appleDefaultResolvedTag: String?
    @State private var appleDefaultChecked = false
    @State private var appleInstalling = false
    @State private var appleInstallProgress: Double?
    @State private var appleInstallFailed: String?
    /// Bumped when a provider's model override or local selection changes so
    /// ServiceCard subtitles (e.g. OpenRouter's chosen model) redraw at once.
    @State private var modelRevision = 0
    /// Whether this Mac has Apple's on-device transcriber at all. Read once:
    /// both the card and the setup rows ask, and neither should call into the
    /// framework while laying out.
    @State private var appleAvailable = AppleSpeech.isAvailable
    @State private var unloadWhenIdle = SettingsStore().unloadLocalModelWhenIdle
    @State private var idleMinutes = SettingsStore().localModelIdleMinutes
    @State private var ggufModelID = SettingsStore().ggufModel?.id
    @State private var ggufProgress: Double?
    @State private var ggufFailed: String?
    @State private var vocabularyBoosting = SettingsStore().parakeetVocabularyBoosting
    @State private var ctcInstalled = ParakeetVocabulary.isInstalled
    @State private var ctcProgress: Double?
    @State private var ctcFailed: String?
    /// The Azure fields are drafts, like the Gemini overrides: they commit on
    /// Return or on leaving the field, never per keystroke.
    private enum AzureField: Hashable { case resource, deployment }
    @FocusState private var focusedAzureField: AzureField?

    private var hasStoredKey: Bool {
        status == .stored || status == .valid || status == .savedOffline
    }

    /// Whether each service could transcribe right now: key saved (and, for
    /// Microsoft, a valid resource), or for Parakeet, the model downloaded.
    @State private var readiness: [Provider: Bool] = [:]

    var body: some View {
        Group {
            serviceGroup("Cloud services", Provider.offered.filter { !$0.isOnDevice })
            serviceGroup("On this Mac", Provider.offered.filter(\.isOnDevice))

            if provider != .gemini {
                Section {
                    if provider == .parakeet {
                        parakeetRows
                    } else if provider == .appleSpeech {
                        appleSpeechRows
                    } else if provider == .gguf {
                        ggufRows
                    } else if let account = provider.keychainAccount {
                        if provider == .microsoft { microsoftRows }
                        // Before the key: saving a key also checks the model.
                        if provider == .openRouter { OpenRouterModelPicker() }
                        keyRows(account)
                    }
                } header: {
                    Text(provider.isOnDevice ? "On-device model" : "\(provider.displayName) setup")
                }
            }
        }
        .onChange(of: provider) { _, chosen in
            refreshStatus(for: chosen)
            guard chosen != settings.transcriptionProvider else { return }
            settings.setTranscriptionProvider(chosen)
        }
        .onAppear {
            refreshStatus(for: provider)
            refreshReadiness()
            refreshAppleSpeech()
            Task { parakeetPreparing = await ParakeetModel.isPreparing() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .parakeetReadinessDidChange).receive(on: RunLoop.main)) { note in
            parakeetPreparing = note.object as? ParakeetModel.Readiness == .preparing
        }
        .onReceive(NotificationCenter.default.publisher(for: .gtSettingDidChange).receive(on: RunLoop.main)) { note in
            let key = note.object as? String
            switch key {
            case "transcriptionProvider":
                provider = settings.transcriptionProvider
            case "apiKey":
                modelInstalled = ParakeetModel.isInstalled
                refreshReadiness()
            case "microsoftResource":
                refreshReadiness()
            case "parakeetVariant":
                parakeetVariant = settings.parakeetVariant
                modelInstalled = ParakeetModel.isInstalled
                modelRevision += 1
                refreshReadiness()
            case "ggufModel":
                ggufModelID = settings.ggufModel?.id
                modelRevision += 1
                refreshReadiness()
            case "appleSpeechLocale", "appleSpeechInstalled":
                refreshAppleSpeech()
            case _ where key?.hasPrefix("modelOverride.") == true:
                modelRevision += 1
            default:
                break
            }
        }
    }

    private func refreshReadiness() {
        installedVariants = Set(ParakeetVariant.allCases.filter { ParakeetModel.isInstalled($0) })
        readiness = Dictionary(uniqueKeysWithValues: Provider.offered.map { option in
            let ready: Bool
            switch option {
            case .parakeet:
                ready = ParakeetModel.isInstalled
            case .appleSpeech:
                // The language this provider would actually use has to be
                // installed, not merely some language: a card that says ready
                // while the chosen locale is missing sends the user into a
                // dictation that refuses. `refreshAppleSpeech` fills the
                // installed set in asynchronously.
                ready = appleSpeechReady
            case .gguf:
                ready = SettingsStore().ggufModel.map { GGUFCatalog.isInstalled($0) } ?? false
            case .microsoft:
                ready = KeychainStore.hasKey(.microsoft) && Microsoft.resourceNameProblem(settings.microsoftResource) == nil
            default:
                ready = option.keychainAccount.map { KeychainStore.hasKey($0) } ?? false
            }
            return (option, ready)
        })
    }

    /// One group of service cards. Cloud and on-device are separate groups
    /// because one flat grid made the services that need no key look like the
    /// ones that do, and made each local model read as more clutter rather
    /// than as a choice — a model to download, or the one macOS already has.
    @ViewBuilder
    private func serviceGroup(_ title: String, _ options: [Provider]) -> some View {
        Section {
            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: JotUI.Spacing.s), GridItem(.flexible(), spacing: JotUI.Spacing.s)],
                spacing: JotUI.Spacing.s
            ) {
                ForEach(options, id: \.self) { option in
                    let _ = modelRevision
                    ServiceCard(
                        provider: option,
                        modelName: option.modelName,
                        selected: option == provider,
                        ready: readiness[option] ?? false,
                        blocker: blocker(for: option),
                        preparing: (option == .parakeet && parakeetPreparing)
                            || (option == .appleSpeech && appleInstalling)
                    ) {
                        withAnimation(JotMotion.fastEffects) { provider = option }
                    }
                }
            }
            .padding(.vertical, JotUI.Spacing.xxs)
        } header: {
            Text(title)
        } footer: {
            // The note describes the service you picked, so it belongs under
            // the group holding it rather than at the bottom of both.
            if options.contains(provider) { Text(footer) }
        }
    }

    /// What a card says when it is not ready: the thing this service is
    /// actually waiting for. "Needs a key" for a service that has no key sent
    /// the user hunting for a key page that does not exist.
    private func blocker(for option: Provider) -> String {
        switch option {
        case .parakeet:
            return "Not downloaded"
        case .appleSpeech:
            return appleAvailable ? "Language not installed" : "Not on this Mac"
        case .gguf:
            guard TranscribeNative.isAvailable else { return "Not in this build" }
            return ggufModelID == nil ? "No model chosen" : "Not downloaded"
        default:
            return "Needs a key"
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
            if let link = provider.keyPage {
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
            if !key.isEmpty, let problem = APIKeyText.problem(APIKeyText.clean(key)) { return (problem, true) }
            return KeychainStore.hasKey(account)
                ? ("That key didn't work — your saved key is unchanged.", true)
                : ("\(provider.displayName) didn't accept that key.", true)
        case .saveFailed:
            return ("The key validated but couldn't be saved to your Keychain — try again.", true)
        case .savedOffline:
            return ("Couldn't check it just now — key saved; it'll be checked on your first dictation.", false)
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
        status = failedKeys.removeValue(forKey: provider)
            ?? (provider.keychainAccount.map { KeychainStore.hasKey($0) } == true ? .stored : .missing)
    }

    /// Same rule as the Gemini key: a key the server REJECTED is never saved,
    /// but a check that could not be performed must not wall the user out.
    private func saveAndValidate(_ account: KeychainStore.Account) {
        let typed = key
        let candidate = APIKeyText.clean(typed)
        guard APIKeyText.problem(candidate) == nil else {
            status = .invalid
            return
        }
        commitMicrosoft()
        let chosen = provider
        status = .validating
        Task {
            let check = await ProviderServices.validate(chosen, key: candidate, microsoftResource: resource)
            let outcome: KeyStatus
            switch check {
            case .valid, .unreachable:
                // Saved for the service it was typed for, even if the user has
                // turned to another meanwhile: dropping it lost the new key
                // without a word and kept the old one in use.
                let saved = KeychainStore.saveAPIKey(candidate, account: account)
                outcome = !saved ? .saveFailed : check == .valid ? .valid : .savedOffline
            case .rejected:
                outcome = .invalid
            }
            let failed = outcome == .invalid || outcome == .saveFailed
            guard chosen == provider else {
                if failed { failedKeys[chosen] = outcome }
                return
            }
            if !failed, key == typed { key = "" }
            status = outcome
        }
    }

    // MARK: On-device model

    @ViewBuilder
    private var parakeetRows: some View {
        Picker("Model", selection: $parakeetVariant) {
            ForEach(ParakeetVariant.allCases, id: \.self) { variant in
                Text(ParakeetModel.isInstalled(variant)
                     ? variant.displayName
                     : "\(variant.displayName) — \(variant.downloadSize)")
                    .tag(variant)
            }
        }
        .disabled(downloadProgress != nil)
        .onChange(of: parakeetVariant) { _, chosen in
            downloadFailed = false
            modelInstalled = ParakeetModel.isInstalled(chosen)
            guard chosen != settings.parakeetVariant else { return }
            settings.setParakeetVariant(chosen)
        }
        Text(parakeetVariant.summary)
            .font(JotUI.TypeScale.labelSmall())
            .foregroundStyle(.secondary)
        HStack {
            if let downloadProgress {
                ProgressView(value: downloadProgress)
                Text(downloadProgress.formatted(.percent.precision(.fractionLength(0))))
                    .font(JotUI.TypeScale.labelSmall())
                    .monospacedDigit()
            } else if modelInstalled, parakeetPreparing {
                ProgressView().controlSize(.small)
                Text("Getting \(parakeetVariant.displayName) ready for the Neural Engine — one time only, can take a few minutes.")
                    .font(JotUI.TypeScale.labelSmall())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
            } else if modelInstalled {
                Label("Model on this Mac", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(JotUI.Colors.success)
                Spacer()
                Button("Remove Model…", role: .destructive) {
                    ParakeetModel.remove(parakeetVariant)
                    modelInstalled = false
                }
            } else {
                Button("Download \(parakeetVariant.displayName) (\(parakeetVariant.downloadSize))") { downloadParakeet() }
                Spacer()
            }
        }
        // Switching model leaves the old one on disk; say so, and offer the space back.
        ForEach(ParakeetVariant.allCases.filter { $0 != parakeetVariant && installedVariants.contains($0) }, id: \.self) { other in
            HStack {
                Text("\(other.displayName) is also on this Mac")
                    .font(JotUI.TypeScale.labelSmall())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Remove", role: .destructive) {
                    ParakeetModel.remove(other)
                }
                .controlSize(.small)
            }
        }
        if downloadFailed {
            Text("The download didn't finish — check your connection and try again.")
                .font(JotUI.TypeScale.labelSmall())
                .foregroundStyle(JotUI.Colors.error)
        }
        Toggle("Let the Dictionary guide the model", isOn: $vocabularyBoosting)
            .onChange(of: vocabularyBoosting) { _, on in
                settings.setParakeetVocabularyBoosting(on)
                if on, !ParakeetVocabulary.isInstalled { downloadCtcModel() }
            }
        HStack {
            if let progress = ctcProgress {
                ProgressView(value: progress)
                Text(progress.formatted(.percent.precision(.fractionLength(0))))
                    .font(JotUI.TypeScale.labelSmall())
                    .monospacedDigit()
            } else {
                Text(vocabularyBoosting
                     ? (ctcInstalled
                        ? "Your Dictionary words guide the model while it transcribes, instead of only correcting its text afterwards. This decodes the recording differently, so transcripts may change slightly."
                        : "Needs a second, smaller model for word spotting.")
                     : "Your Dictionary corrects the text after the model has run.")
                    .font(JotUI.TypeScale.labelSmall())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if vocabularyBoosting, !ctcInstalled {
                    Button("Download") { downloadCtcModel() }
                } else if ctcInstalled, !vocabularyBoosting {
                    Button("Remove", role: .destructive) {
                        ParakeetVocabulary.remove()
                        ctcInstalled = false
                    }
                    .controlSize(.small)
                }
            }
        }
        if let ctcFailed {
            Text(ctcFailed)
                .font(JotUI.TypeScale.labelSmall())
                .foregroundStyle(JotUI.Colors.error)
                .fixedSize(horizontal: false, vertical: true)
        }
        idleUnloadRows
    }

    /// Shared by Parakeet and GGUF: both hold hundreds of megabytes of resident
    /// buffers and are unloaded by the same idle sweeper.
    @ViewBuilder
    private var idleUnloadRows: some View {
        Toggle("Give the model back when idle", isOn: $unloadWhenIdle)
            .onChange(of: unloadWhenIdle) { _, on in
                settings.setUnloadLocalModelWhenIdle(on)
            }
        if unloadWhenIdle {
            // The wait is the whole trade-off — memory back sooner against a
            // reload in front of the next dictation — so it is the user's to
            // make. The store clamps to 5 minutes at the low end; these are
            // the choices worth offering inside that.
            Picker("After", selection: $idleMinutes) {
                // The stored value joins the list if it isn't already one of
                // them, so a wait set by hand shows as itself instead of
                // leaving the picker blank — and picking a row still writes
                // one of the offered ones.
                ForEach(Self.idleChoices(including: idleMinutes), id: \.self) { minutes in
                    Text(Duration.seconds(minutes * 60)
                        .formatted(.units(allowed: [.hours, .minutes], width: .wide)))
                        .tag(minutes)
                }
            }
            .onChange(of: idleMinutes) { _, minutes in
                settings.setLocalModelIdleMinutes(minutes)
            }
        }
        Text(unloadWhenIdle
             ? "Frees a few hundred megabytes once the model has gone unused that long. The next dictation reloads it, which takes a few seconds."
             : "The model stays loaded, so every dictation starts immediately.")
            .font(JotUI.TypeScale.labelSmall())
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// The idle waits on offer, with `current` folded in if it is not one of
    /// them.
    private static func idleChoices(including current: Int) -> [Int] {
        let offered = [5, 15, 30, 60, 120]
        return offered.contains(current) ? offered : (offered + [current]).sorted()
    }

    /// A GGUF model: which one, and whether it is downloaded.
    ///
    /// Unlike Parakeet there is no single right choice — these exist for the
    /// languages Parakeet does not cover — so the picker leads with what each
    /// one is for and what it costs to fetch.
    @ViewBuilder
    private var ggufRows: some View {
        Picker("Model", selection: $ggufModelID) {
            Text("None").tag(String?.none)
            ForEach(GGUFCatalog.all, id: \.id) { model in
                Text(GGUFCatalog.isInstalled(model)
                     ? model.displayName
                     : "\(model.displayName) — \(model.downloadSize)")
                    .tag(String?.some(model.id))
            }
        }
        .disabled(ggufProgress != nil)
        .onChange(of: ggufModelID) { _, chosen in
            ggufFailed = nil
            settings.setGGUFModel(chosen)
            refreshReadiness()
        }
        if let model = ggufModelID.flatMap(GGUFCatalog.artifact(id:)) {
            Text(model.summary)
                .font(JotUI.TypeScale.labelSmall())
                .foregroundStyle(.secondary)
            HStack {
                if let progress = ggufProgress {
                    ProgressView(value: progress)
                    Text(progress.formatted(.percent.precision(.fractionLength(0))))
                        .font(JotUI.TypeScale.labelSmall())
                        .monospacedDigit()
                } else if GGUFCatalog.isInstalled(model) {
                    Label("Model on this Mac", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(JotUI.Colors.success)
                    Spacer()
                    Button("Remove Model…", role: .destructive) {
                        GGUFCatalog.remove(model)
                        refreshReadiness()
                    }
                } else {
                    Button("Download \(model.displayName) (\(model.downloadSize))") {
                        downloadGGUF(model)
                    }
                    Spacer()
                }
            }
            // The weights are someone else's work; say whose and under what.
            Text("\(model.licence) · \(model.repository)")
                .font(JotUI.TypeScale.labelSmall())
                .foregroundStyle(.secondary)
            if let failure = ggufFailed {
                Text(failure)
                    .font(JotUI.TypeScale.labelSmall())
                    .foregroundStyle(JotUI.Colors.error)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        idleUnloadRows
    }

    private func downloadGGUF(_ model: GGUFCatalog.Artifact) {
        ggufFailed = nil
        ggufProgress = 0
        Task {
            do {
                try await GGUFDownloader.shared.install(model) { fraction in
                    Task { @MainActor in ggufProgress = fraction }
                }
                await MainActor.run {
                    ggufProgress = nil
                    refreshReadiness()
                }
            } catch {
                await MainActor.run {
                    ggufProgress = nil
                    ggufFailed = (error as? GGUFDownloader.Failure).map(Self.describe)
                        ?? error.localizedDescription
                }
            }
        }
    }

    /// The first line is what went wrong; the rest is what to do about it.
    private static func describe(_ failure: GGUFDownloader.Failure) -> String {
        switch failure {
        case .unreachable(let message): return message
        case .rangeMismatch, .tooMuchData, .emptyPiece:
            return "The download didn't arrive intact.\n\n\(GGUFDownloader.failureAdvice)"
        case .cancelled: return "Download stopped."
        case .install(let message): return message
        }
    }

    /// Apple Speech's setup: which language, and whether its assets are here.
    /// There is no model file of ours to manage — the assets belong to the OS,
    /// so "Download" asks macOS for them and "Release" hands them back.
    @ViewBuilder
    private var appleSpeechRows: some View {
        if !appleAvailable {
            Label("This Mac has no on-device Apple speech model", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(JotUI.Colors.error)
        } else {
            Picker("Language", selection: $appleLanguageTag) {
                Text("Follow the Mac's language").tag(String?.none)
                ForEach(appleLocales, id: \.identifier) { locale in
                    let tag = locale.identifier(.bcp47)
                    Text(appleInstalled.contains(tag)
                         ? (locale.localizedString(forIdentifier: locale.identifier) ?? tag)
                         : "\((locale.localizedString(forIdentifier: locale.identifier) ?? tag)) — not downloaded")
                        .tag(String?.some(tag))
                }
            }
            .disabled(appleInstalling)
            .onChange(of: appleLanguageTag) { _, chosen in
                appleInstallFailed = nil
                guard chosen != settings.appleSpeechLocale?.identifier(.bcp47) else { return }
                settings.setAppleSpeechLocale(chosen.map(Locale.init(identifier:)))
                refreshReadiness()
            }
            Text("Apple's model runs entirely on this Mac. macOS owns the language files, so they are shared with Dictation and cost \(AppIdentity.displayName) no download of its own.")
                .font(JotUI.TypeScale.labelSmall())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if let progress = appleInstallProgress {
                    ProgressView(value: progress)
                    Text(progress.formatted(.percent.precision(.fractionLength(0))))
                        .font(JotUI.TypeScale.labelSmall())
                        .monospacedDigit()
                } else if appleInstalling {
                    ProgressView().controlSize(.small)
                    Text("Asking macOS for the language files…")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(.secondary)
                    Spacer()
                } else if appleSpeechReady {
                    Label("Language ready on this Mac", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(JotUI.Colors.success)
                    Spacer()
                } else if appleLanguageTag == nil, appleDefaultChecked, appleDefaultResolvedTag == nil {
                    Text("Apple Speech has no model for this Mac's language — pick one above.")
                        .font(JotUI.TypeScale.labelSmall())
                        .foregroundStyle(JotUI.Colors.error)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                } else {
                    Button("Download language") { installAppleSpeech() }
                    Spacer()
                }
            }
            if let appleInstallFailed {
                Text(appleInstallFailed)
                    .font(JotUI.TypeScale.labelSmall())
                    .foregroundStyle(JotUI.Colors.error)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Whether the language this provider would actually use is installed.
    private var appleSpeechReady: Bool {
        guard let chosen = appleLanguageTag else {
            // Following the Mac's language: the Mac's OWN resolved locale must
            // be installed, not merely any preinstalled locale like en-US.
            guard let resolved = appleDefaultResolvedTag else { return false }
            return appleInstalled.contains(resolved)
        }
        return appleInstalled.contains(chosen)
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
                appleLanguageTag = settings.appleSpeechLocale?.identifier(.bcp47)
                refreshReadiness()
            }
        }
    }

    private func installAppleSpeech() {
        appleInstallFailed = nil
        appleInstalling = true
        appleInstallProgress = nil
        Task {
            // Nothing chosen means "follow the Mac", so install what the
            // resolver would pick rather than guessing English.
            let requested = appleLanguageTag.map(Locale.init(identifier:)) ?? .current
            guard let target = await AppleSpeech.resolvedLocale(for: requested) else {
                await MainActor.run {
                    appleInstalling = false
                    appleInstallFailed = "Apple Speech has no model for this language."
                }
                return
            }
            do {
                try await AppleSpeech.install(target) { fraction in
                    Task { @MainActor in appleInstallProgress = fraction }
                }
                await MainActor.run {
                    appleInstalling = false
                    appleInstallProgress = nil
                }
                refreshAppleSpeech()
            } catch {
                await MainActor.run {
                    appleInstalling = false
                    appleInstallProgress = nil
                    appleInstallFailed = "macOS couldn't fetch the language files: \(error.localizedDescription)"
                }
            }
        }
    }

    /// The word-spotting model vocabulary boosting needs. Separate from the
    /// main model, and only fetched when the user turns boosting on.
    private func downloadCtcModel() {
        ctcFailed = nil
        ctcProgress = 0
        Task {
            do {
                try await ParakeetVocabulary.download { fraction in
                    Task { @MainActor in ctcProgress = fraction }
                }
                await MainActor.run {
                    ctcProgress = nil
                    ctcInstalled = ParakeetVocabulary.isInstalled
                }
            } catch {
                await MainActor.run {
                    ctcProgress = nil
                    ctcFailed = "The word-spotting model didn't download: \(error.localizedDescription)"
                    // Leaving the switch on with no model would silently do
                    // nothing, so it goes back off.
                    vocabularyBoosting = false
                    settings.setParakeetVocabularyBoosting(false)
                }
            }
        }
    }

    private func downloadParakeet() {
        downloadFailed = false
        downloadProgress = 0
        Task {
            do {
                try await ParakeetModel.download(parakeetVariant) { fraction in
                    // A late update must not bring back a finished bar.
                    Task { @MainActor in if downloadProgress != nil { downloadProgress = fraction } }
                }
                modelInstalled = ParakeetModel.isInstalled(parakeetVariant)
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
            return "Gemini transcribes your recordings. Every other service uses your own key with that company — or runs on this Mac, with no key and no network at all."
        case .parakeet:
            return "Parakeet runs entirely on this Mac's Neural Engine — after the one-time download from Hugging Face, your recordings never leave it. Your Dictionary always corrects spellings afterwards, and with vocabulary boosting on it also guides the model while it transcribes."
                + Self.sharedNote(provider)
        case .appleSpeech:
            return "Apple's own model runs entirely on this Mac, with no key and no network — macOS owns the language files, so there is nothing for \(AppIdentity.displayName) to download. Your Dictionary guides the model while it transcribes and corrects spellings afterwards."
                + Self.sharedNote(provider)
        case .gguf:
            return "A model you choose, running on this Mac's GPU after a one-time download from Hugging Face — for the languages Parakeet doesn't cover. Your recordings never leave the Mac, and your Dictionary guides the model while it transcribes."
                + Self.sharedNote(provider)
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
            return "Recordings go to xAI (api.x.ai) under your key." + Self.sharedNote(provider)
        case .openRouter:
            return "Recordings go to OpenRouter (openrouter.ai) under your key, which passes them to the company serving the model you pick below — Google, OpenAI, ElevenLabs, Deepgram and more. Your OpenRouter privacy settings decide which of them may receive it." + Self.sharedNote(provider)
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

/// How a service is drawn in Settings. Generic symbols, never the vendors'
/// logos (trademarks).
extension SettingsStore.TranscriptionProvider {
    var symbol: String {
        switch self {
        case .gemini: return "sparkles"
        case .meta: return "infinity"
        case .microsoft: return "square.grid.2x2.fill"
        case .elevenLabs: return "waveform"
        case .openAI: return "circle.hexagongrid.fill"
        case .xai: return "bolt.fill"
        case .openRouter: return "arrow.triangle.branch"
        case .parakeet: return "cpu"
        case .appleSpeech: return "apple.logo"
        case .gguf: return "shippingbox"
        }
    }

    /// Where a user gets this service's API key.
    var keyPage: URL? {
        switch self {
        case .gemini: return URL(string: "https://aistudio.google.com/apikey")
        case .meta: return URL(string: "https://dev.meta.ai")
        case .microsoft: return URL(string: "https://portal.azure.com")
        case .elevenLabs: return URL(string: "https://elevenlabs.io/app/settings/api-keys")
        case .openAI: return URL(string: "https://platform.openai.com/api-keys")
        case .xai: return URL(string: "https://console.x.ai")
        case .openRouter: return URL(string: "https://openrouter.ai/settings/keys")
        case .parakeet, .appleSpeech, .gguf: return nil
        }
    }

    var tint: Color {
        switch self {
        case .gemini: return JotUI.Colors.Tile.gemini
        case .meta: return JotUI.Colors.Tile.meta
        case .microsoft: return JotUI.Colors.Tile.microsoft
        case .elevenLabs: return JotUI.Colors.Tile.elevenLabs
        case .openAI: return JotUI.Colors.Tile.openAI
        case .xai: return JotUI.Colors.Tile.xai
        case .openRouter: return JotUI.Colors.Tile.openRouter
        case .parakeet: return JotUI.Colors.Tile.parakeet
        case .appleSpeech: return JotUI.Colors.Tile.appleSpeech
        case .gguf: return JotUI.Colors.Tile.gguf
        }
    }
}

/// OpenRouter's model, chosen from its live speech-to-text catalog. The list
/// changes as vendors join, so it is read when the row appears rather than
/// baked into the app; a model pinned in Advanced that the catalog does not
/// list stays shown as the selection.
private struct OpenRouterModelPicker: View {
    private let settings = SettingsStore()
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
            settings.setModelOverride(chosen == OpenRouter.defaultModel ? nil : chosen, for: .openRouter)
        }
        .task {
            catalog = await OpenRouter.transcriptionModels()
            loading = false
        }
        .onReceive(NotificationCenter.default.publisher(for: .gtSettingDidChange).receive(on: RunLoop.main)) { note in
            if note.object as? String == SettingsStore.modelOverrideKey(.openRouter) { model = OpenRouter.model }
        }
        HStack {
            Text(caption)
                .font(JotUI.TypeScale.labelSmall())
                .foregroundStyle(.secondary)
            Spacer()
            if let browse = URL(string: "https://openrouter.ai/models?output_modalities=transcription") {
                Link("Compare models", destination: browse)
                    .font(JotUI.TypeScale.labelSmall())
            }
        }
    }

    private var caption: String {
        if loading { return "Loading OpenRouter's speech-to-text models…" }
        if catalog.isEmpty { return "Couldn't load OpenRouter's model list — you can type a model in Advanced." }
        return "\(catalog.count) models. Dictionary terms are left off for a model that can't take them."
    }
}

/// One selectable service: who, which model, what it can do, and whether it
/// is ready to use.
private struct ServiceCard: View {
    typealias Provider = SettingsStore.TranscriptionProvider

    let provider: Provider
    let modelName: String
    let selected: Bool
    let ready: Bool
    /// What this service is waiting for, shown when it is not ready.
    let blocker: String
    var preparing = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: JotUI.Spacing.xs) {
                HStack(spacing: JotUI.Spacing.xs) {
                    IconTile(
                        symbol: provider.symbol, color: provider.tint,
                        size: JotUI.Settings.serviceTileSize, glyph: JotUI.Settings.serviceTileGlyph,
                        radius: JotUI.Settings.serviceTileRadius
                    )
                    VStack(alignment: .leading, spacing: JotUI.Settings.lineGap) {
                        Text(provider.displayName)
                            .font(JotUI.TypeScale.title())
                            .foregroundStyle(JotUI.Colors.onSurface)
                        Text(modelName)
                            .font(JotUI.TypeScale.labelSmall())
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
                    Chip(provider.isOnDevice ? "On this Mac" : "Cloud")
                    if provider.supportsSmart { Chip("Smart") }
                    if provider.supportsLive { Chip("Live") }
                    Spacer(minLength: 0)
                    readinessLabel
                }
            }
            .padding(JotUI.Spacing.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: JotUI.Radius.medium, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: JotUI.Radius.medium, style: .continuous)
                    .fill(selected ? JotUI.Colors.primaryContainer.opacity(JotUI.Settings.selectedCardTint)
                          : hovering ? Color.primary.opacity(JotUI.StateLayer.hover)
                          : Color.clear)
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
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(provider.displayName), \(modelName), \(readinessText)")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private var readinessText: String {
        if preparing { return "Preparing…" }
        if ready { return "Ready" }
        return blocker
    }

    private var readinessLabel: some View {
        HStack(spacing: JotUI.Spacing.xxs) {
            Circle()
                .fill(preparing ? JotUI.Colors.primary : ready ? JotUI.Colors.success : JotUI.Colors.outline)
                .frame(width: JotUI.Onboarding.dotSize, height: JotUI.Onboarding.dotSize)
            Text(readinessText)
                .font(JotUI.TypeScale.labelSmall())
                .foregroundStyle(ready ? JotUI.Colors.success : JotUI.Colors.onSurfaceVariant)
        }
    }
}

/// A small capability label on a service card.
private struct Chip: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(JotUI.TypeScale.labelSmall())
            .foregroundStyle(JotUI.Colors.onSurfaceVariant)
            .padding(.horizontal, JotUI.Settings.chipHorizontalPadding)
            .padding(.vertical, JotUI.Settings.chipVerticalPadding)
            .background(Capsule().fill(JotUI.Colors.surfaceContainer))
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
                    HStack(spacing: 4) {
                        Text("Created by")
                            .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                        if let url = AppIdentity.creatorURL {
                            Link(creator, destination: url)
                        } else {
                            Text(creator)
                                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                        }
                    }
                    .font(JotUI.TypeScale.body())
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

            Text(AppIdentity.creator == nil
                 ? "Open source under the Apache License 2.0.\nThis is not an officially supported Google product."
                 : "Open source under the Apache License 2.0.")
                .font(JotUI.TypeScale.labelSmall())
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                .multilineTextAlignment(.center)
                .padding(.top, JotUI.Spacing.xs)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
