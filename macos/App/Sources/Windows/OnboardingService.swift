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
import SwiftUI

/// "On this Mac or in the cloud?", then only what that answer needs.
///
/// Everything picked here is a draft. Settings change when the user presses
/// Continue, Download or Save, so looking around never switches the service.
///
/// Layout follows the Human Interface Guidelines (read 2026-12-30): Onboarding
/// ("Postpone nonessential setup", "Don't let large downloads hinder
/// onboarding"), Privacy ("Process data on the device where possible") and
/// Disclosure controls (one per view, with a label that says what it hides).
/// One obvious way in, with your own key as the second, is also how the Codex
/// app signs people in (developers.openai.com/codex/auth, read 2026-12-30).
struct ServiceSetupScreen: View {
    typealias Provider = SettingsStore.TranscriptionProvider

    private enum Place { case thisMac, cloud }

    private enum SaveState: Equatable {
        case idle, validating
        case rejected(String)
        case saveFailed
        case savedUnverified
        case savedLookupRefused
    }

    private enum AppleStatus: Equatable {
        case checking, unavailable, unsupported
        case missing(Locale)
        case ready(Locale)
    }

    /// What Apple Speech's status depends on; a change checks again.
    private struct AppleQuery: Equatable {
        var shown: Bool
        var language: String?
        var downloading: Bool
        var activations: Int
    }

    /// A model this app downloads itself, from Hugging Face.
    private struct DownloadableModel {
        let item: ModelDownloads.Item
        let name: String
        let summary: String
        let size: String
        let installed: Bool
    }

    private struct PrimaryAction {
        let title: String
        var enabled = true
        /// Whether pressing it leaves this step with a service chosen.
        var continues = false
        let perform: () -> Void
    }

    let onNext: () -> Void
    let isCurrent: () -> Bool

    private let settings = ObservableSettings.shared
    private let downloads = ModelDownloads.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var place: Place
    @State private var localProvider: Provider
    @State private var cloudProvider: Provider?
    @State private var openRouterDraft: String?
    @State private var showingOtherModels = false

    @State private var key = ""
    @State private var resource = SettingsStore().microsoftResource
    @State private var saveState: SaveState = .idle
    @State private var replacing = false
    /// Cancelled when the user picks something else, presses Cancel or leaves,
    /// so a check that finishes later saves nothing and moves no one.
    @State private var saveTask: Task<Void, Never>?

    @State private var variant = SettingsStore().parakeetVariant
    @State private var preparing = false
    @State private var ggufID = SettingsStore().ggufModel?.id
    @State private var tinyASR = SettingsStore().tinyASRSelection
    @State private var selectionFailed = false

    /// A BCP-47 tag, or nil to follow the Mac's language.
    @State private var appleLanguage = SettingsStore().appleSpeechLocale?.identifier(.bcp47)
    @State private var appleLocales: [Locale] = []
    @State private var appleStatus: AppleStatus = .checking
    @State private var checkedApple: AppleQuery?
    @State private var activations = 0

    init(onNext: @escaping () -> Void, isCurrent: @escaping () -> Bool) {
        self.onNext = onNext
        self.isCurrent = isCurrent
        let saved = SettingsStore().onboardingProvider
        let savedLocal = saved.flatMap { $0.isOnDevice ? $0 : nil }
        let savedCloud = saved.flatMap { $0.isOnDevice ? nil : $0 }
        _place = State(initialValue: savedCloud == nil ? .thisMac : .cloud)
        _localProvider = State(initialValue: savedLocal ?? (AppleSpeech.isAvailable ? .appleSpeech : .parakeet))
        _cloudProvider = State(initialValue: savedCloud)
    }

    private var provider: Provider? { place == .thisMac ? localProvider : cloudProvider }

    var body: some View {
        ScreenScaffold(
            "Choose how to transcribe.",
            "You can change this anytime in Settings."
        ) {
            VStack(alignment: .leading, spacing: JotUI.Spacing.s) {
                if settings.selectedProvider == nil {
                    setupCaption("Your saved service isn’t available. Choose a service to resume dictation.", isError: true)
                }
                placeCards
                SetupCard { setup }
                if selectionFailed {
                    setupCaption("Couldn’t save your selection. Choose a service again.", isError: true)
                }
                actions
            }
        }
        .task { preparing = await ParakeetModel.isPreparing() }
        .task(id: appleQuery) { await refreshApple(appleQuery) }
        .onDisappear { cancelCheck() }
        .onReceive(NotificationCenter.default.publisher(for: .parakeetReadinessDidChange).receive(on: RunLoop.main)) { note in
            preparing = note.object as? ParakeetModel.Readiness == .preparing
        }
        // macOS can finish a language download by itself after a failed try.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            activations += 1
        }
        .onChange(of: key) { clearRefusal() }
        .onChange(of: resource) { clearRefusal() }
        .onChange(of: settings.geminiConfig) {
            guard provider == .gemini else { return }
            cancelCheck()
            key = ""
            saveState = .idle
        }
        .onChange(of: saveState) { _, state in
            if let notice = notice(for: state) { AccessibilityNotification.Announcement(notice.text).post() }
        }
    }

    // MARK: - On this Mac or cloud

    private var placeCards: some View {
        HStack(spacing: JotUI.Spacing.s) {
            PlaceCard(
                symbol: "laptopcomputer", title: "On this Mac",
                detail: "Private and offline. No API key needed.",
                selected: place == .thisMac
            ) { select { place = .thisMac } }
            PlaceCard(
                symbol: "cloud", title: "Cloud service",
                detail: "Send audio to a provider using your API key.",
                selected: place == .cloud
            ) { select { place = .cloud } }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Every change of service goes through here: the check in flight belongs
    /// to the old one, and so does the key in the field.
    private func select(_ change: () -> Void) {
        cancelCheck()
        withAnimation(reduceMotion ? JotMotion.reducedMotion : JotMotion.fastEffects) {
            change()
            key = ""
            openRouterDraft = nil
            resource = SettingsStore().microsoftResource
            saveState = .idle
            selectionFailed = false
            replacing = false
            showingOtherModels = false
        }
    }

    @ViewBuilder
    private var setup: some View {
        VStack(alignment: .leading, spacing: JotUI.Spacing.s) {
            if place == .cloud {
                cloudSetup
            } else {
                localSetup
                otherModels
            }
        }
    }

    // MARK: - Buttons

    private var actions: some View {
        let primary = primaryAction
        return HStack(spacing: JotUI.Spacing.m) {
            PrimaryButton(title: primary.title, disabled: !primary.enabled, isDefault: true) {
                guard isCurrent() else { return }
                primary.perform()
            }
            if saveState == .validating {
                ProgressView().controlSize(.small)
                SecondaryButton(title: "Cancel", style: .body, action: cancelCheck)
                    .keyboardShortcut(.cancelAction)
            } else if !primary.continues {
                SecondaryButton(title: "Set Up Later", style: .body, action: onNext)
            }
        }
    }

    private var primaryAction: PrimaryAction {
        let blocked = PrimaryAction(title: "Continue", enabled: false) {}
        let proceed = PrimaryAction(title: "Continue", continues: true) {
            if commit() { onNext() }
        }
        guard let provider else { return blocked }
        if !provider.isOnDevice {
            if saveState == .validating { return PrimaryAction(title: "Checking key…", enabled: false) {} }
            return showingField ? PrimaryAction(title: "Save & continue", enabled: canSave) { save() } : proceed
        }
        if provider == .appleSpeech {
            if downloads.isRunning(.appleSpeech) { return proceed }
            guard checkedApple?.language == appleLanguage else { return blocked }
            switch appleStatus {
            case .checking, .unavailable, .unsupported: return blocked
            case .ready: return proceed
            case .missing(let locale):
                return PrimaryAction(title: downloadTitle("Download language", .appleSpeech)) {
                    guard commit() else { return }
                    downloads.start(.appleSpeech) { try await AppleSpeech.install(locale, progress: $0) }
                }
            }
        }
        if provider == .tinyASR {
            _ = settings.revision
            guard TinyASRRuntime.isAvailable, let pack = tinyASR?.pack else { return blocked }
            let item = ModelDownloads.Item.tinyASR(pack.id)
            if downloads.isRunning(item) || TinyASRCatalog.isInstalled(pack) { return proceed }
            return PrimaryAction(title: downloadTitle("Download pack", item)) {
                guard commit() else { return }
                TinyASRSetup.download(pack)
            }
        }
        guard let model = downloadableModel, provider != .gguf || TranscribeNative.isAvailable else { return blocked }
        if model.installed || downloads.isRunning(model.item) { return proceed }
        return PrimaryAction(title: downloadTitle("Download model", model.item)) { downloadModel() }
    }

    private func downloadTitle(_ title: String, _ item: ModelDownloads.Item) -> String {
        downloads.failure(item) == nil ? title : "Try again"
    }

    /// The one place a draft becomes the setting. The model goes first, so
    /// whatever reacts to the new service already finds the right one.
    private func commit() -> Bool {
        guard let provider else { return false }
        let store = SettingsStore()
        switch provider {
        case .appleSpeech:
            if appleLanguage != store.appleSpeechLocale?.identifier(.bcp47) {
                store.setAppleSpeechLocale(appleLanguage.map(Locale.init(identifier:)))
            }
        case .parakeet:
            if variant != store.parakeetVariant { store.setParakeetVariant(variant) }
        case .gguf:
            if ggufID != store.ggufModel?.id { store.setGGUFModel(ggufID) }
        case .openRouter:
            if let openRouterDraft { settings.openRouterModel = openRouterDraft }
        case .tinyASR, .gemini, .meta, .microsoft, .elevenLabs, .openAI, .xai:
            break
        }
        selectionFailed = !settings.selectProvider(provider, tinyASR: tinyASR)
        return !selectionFailed
    }

    // MARK: - On this Mac

    @ViewBuilder
    private var localSetup: some View {
        switch localProvider {
        case .appleSpeech:
            ServiceHeader(provider: .appleSpeech, detail: "Built into macOS. Recordings never leave this Mac.")
            appleSetup
        case .tinyASR:
            ServiceHeader(provider: .tinyASR, detail: "Transcribes one language on this Mac after you finish speaking.")
            TinyASRSetup(selection: tinyASR, onboarding: true) { tinyASR = $0 }
            if let tinyASR, downloads.isRunning(.tinyASR(tinyASR.packID)) {
                setupCaption("You can continue. Dictations wait in History until the pack is ready.")
            }
        case .gguf:
            ServiceHeader(provider: .gguf, detail: "Open models for more languages. Recordings never leave this Mac.")
            if TranscribeNative.isAvailable {
                Picker("Model", selection: $ggufID) {
                    Text("Choose a model").tag(String?.none)
                    ForEach(GGUFCatalog.all, id: \.id) { Text($0.displayName).tag(String?.some($0.id)) }
                }
                .disabled(downloads.isRunning(.gguf))
                .onChange(of: ggufID) { downloads.clearFailure(.gguf) }
                modelStatus
            } else {
                setupCaption("This build can't run these models. Pick another one below.", isError: true)
            }
        default:
            ServiceHeader(provider: .parakeet, detail: "NVIDIA's model. Recordings never leave this Mac.")
            Picker("Model", selection: $variant) {
                ForEach(ParakeetVariant.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(downloads.isRunning(.parakeet))
            .onChange(of: variant) { downloads.clearFailure(.parakeet) }
            modelStatus
        }
    }

    private var otherModels: some View {
        VStack(alignment: .leading, spacing: JotUI.Spacing.xs) {
            Button {
                withAnimation(reduceMotion ? JotMotion.reducedMotion : JotMotion.defaultSpatial) {
                    showingOtherModels.toggle()
                }
            } label: {
                HStack(spacing: JotUI.Spacing.xs) {
                    Image(systemName: "chevron.right")
                        .rotationEffect(.degrees(showingOtherModels ? 90 : 0))
                        .accessibilityHidden(true)
                    Text("Other on-device models")
                }
                .jotFont(.label)
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(showingOtherModels ? "Expanded" : "Collapsed")

            if showingOtherModels {
                ForEach(Provider.offered.filter { $0.isOnDevice && $0 != localProvider }, id: \.self) { option in
                    SelectableCard(selected: false, action: { select { localProvider = option } }) {
                        ServiceHeader(provider: option, detail: Self.localDetail(option))
                            .padding(JotUI.Spacing.xs)
                    }
                }
            }
        }
    }

    private static func localDetail(_ option: Provider) -> String {
        switch option {
        case .appleSpeech: "Built into macOS. The simplest choice."
        case .parakeet: "25 European languages. Needs a one-time download."
        case .tinyASR: "Small language packs. No Telegram account needed."
        default: "Whisper and others, for more languages. Needs a download."
        }
    }

    // MARK: Apple Speech

    private var appleQuery: AppleQuery {
        AppleQuery(
            shown: provider == .appleSpeech, language: appleLanguage,
            downloading: downloads.isRunning(.appleSpeech), activations: activations
        )
    }

    /// Asks macOS what it has, and downloads nothing. `.task(id:)` cancels the
    /// check for a language that is no longer picked, and a cancelled check
    /// writes nothing.
    private func refreshApple(_ query: AppleQuery) async {
        guard query.shown else { return }
        // Coming back to the app checks quietly; any other change starts over.
        var previous = checkedApple
        previous?.activations = query.activations
        if previous != query { appleStatus = .checking }

        guard AppleSpeech.isAvailable else {
            appleStatus = .unavailable
            return
        }
        if appleLocales.isEmpty {
            let supported = await AppleSpeech.supportedLocales()
            guard !Task.isCancelled else { return }
            appleLocales = supported.sorted { Self.name($0).localizedStandardCompare(Self.name($1)) == .orderedAscending }
        }
        // The same two questions, in the same order, as `AppleSpeechEngine`.
        let target = await AppleSpeech.resolvedLocale(for: query.language.map(Locale.init(identifier:)) ?? .current)
        var status = AppleStatus.unsupported
        if let target { status = await AppleSpeech.isInstalled(target) ? .ready(target) : .missing(target) }
        guard !Task.isCancelled else { return }
        checkedApple = query
        appleStatus = status
    }

    private static func name(_ locale: Locale) -> String {
        Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier(.bcp47)
    }

    @ViewBuilder
    private var appleSetup: some View {
        if !appleLocales.isEmpty {
            Picker("Language", selection: $appleLanguage) {
                Text("This Mac's language").tag(String?.none)
                ForEach(appleLocales, id: \.identifier) { locale in
                    Text(Self.name(locale)).tag(String?.some(locale.identifier(.bcp47)))
                }
            }
            .disabled(downloads.isRunning(.appleSpeech))
            .onChange(of: appleLanguage) { downloads.clearFailure(.appleSpeech) }
        }
        if downloads.isRunning(.appleSpeech) {
            downloadProgress(.appleSpeech, "macOS is downloading the language")
        } else {
            switch appleStatus {
            case .checking:
                HStack(spacing: JotUI.Spacing.xs) {
                    ProgressView().controlSize(.small)
                    setupCaption("Checking this Mac…")
                }
            case .unavailable:
                setupCaption("Apple Speech isn't available on this Mac. Pick another model below, or a cloud service.", isError: true)
            case .unsupported:
                setupCaption("Apple Speech doesn't have this language. Pick the one you speak, or another model below.", isError: true)
            case .ready(let locale):
                ReadyLabel("\(Self.name(locale)) is ready. Nothing to download.")
            case .missing(let locale):
                if let failure = downloads.failure(.appleSpeech) {
                    setupCaption("macOS couldn't download \(Self.name(locale)): \(failure.localizedDescription)", isError: true)
                } else {
                    setupCaption("\(Self.name(locale)) needs a one-time download from Apple. After that it works offline.")
                }
            }
        }
    }

    // MARK: Parakeet and GGUF

    private var downloadableModel: DownloadableModel? {
        _ = settings.revision
        switch localProvider {
        case .parakeet:
            return DownloadableModel(
                item: .parakeet, name: variant.displayName, summary: variant.summary,
                size: variant.downloadSize, installed: ParakeetModel.isInstalled(variant)
            )
        case .gguf:
            return ggufID.flatMap(GGUFCatalog.artifact(id:)).map {
                DownloadableModel(
                    item: .gguf, name: $0.displayName, summary: $0.summary,
                    size: $0.downloadSize, installed: GGUFCatalog.isInstalled($0)
                )
            }
        default:
            return nil
        }
    }

    private func downloadModel() {
        guard commit() else { return }
        switch localProvider {
        case .parakeet:
            let chosen = variant
            downloads.start(.parakeet) { try await ParakeetModel.download(chosen, progress: $0) }
        case .gguf:
            guard let model = ggufID.flatMap(GGUFCatalog.artifact(id:)) else { return }
            downloads.start(.gguf) { try await GGUFDownloader.shared.install(model, progress: $0) }
        default:
            break
        }
    }

    @ViewBuilder
    private var modelStatus: some View {
        if let model = downloadableModel {
            setupCaption("\(model.summary) · \(model.size)")
            if downloads.isRunning(model.item) {
                downloadProgress(model.item, "Downloading from Hugging Face")
            } else if model.installed {
                ReadyLabel("\(model.name) is on this Mac.")
                if model.item == .parakeet, preparing {
                    HStack(spacing: JotUI.Spacing.xs) {
                        ProgressView().controlSize(.small)
                        setupCaption("Getting it ready for the Neural Engine. This happens once and takes a minute or two. You can carry on.")
                    }
                }
            } else if let failure = downloads.failure(model.item) {
                setupCaption(Self.describe(failure), isError: true)
            } else {
                setupCaption("A one-time download from Hugging Face. After that it works offline.")
            }
        }
    }

    private static func describe(_ failure: any Error) -> String {
        switch failure as? GGUFDownloader.Failure {
        case .unreachable(let message), .install(let message): message
        case .rangeMismatch, .tooMuchData, .emptyPiece: "The download didn't arrive intact. \(GGUFDownloader.failureAdvice)"
        case .cancelled: "Download stopped."
        case nil: "The download didn't finish. Check your connection and try again."
        }
    }

    private func downloadProgress(_ item: ModelDownloads.Item, _ title: String) -> some View {
        let fraction = downloads.progress(item)
        let percent = fraction.map { " — \($0.formatted(.percent.precision(.fractionLength(0))))" } ?? "…"
        return VStack(alignment: .leading, spacing: JotUI.Spacing.xxs) {
            ProgressView(value: fraction)
                .progressViewStyle(.linear)
                .accessibilityLabel(title)
            setupCaption(title + percent).monospacedDigit()
            setupCaption("You can continue. Anything you dictate before it finishes waits in History.")
        }
    }

    // MARK: - Cloud

    private var stored: Bool { cloudProvider.map { settings.isProviderReady($0) } ?? false }
    private var showingField: Bool { !stored || replacing }
    private var cleanedKey: String { APIKeyText.clean(key) }
    private var resourceProblem: String? {
        cloudProvider == .microsoft ? Microsoft.resourceNameProblem(resource) : nil
    }
    private var canSave: Bool { !cleanedKey.isEmpty && resourceProblem == nil }

    @ViewBuilder
    private var cloudSetup: some View {
        Picker("Service", selection: Binding(
            get: { cloudProvider },
            set: { chosen in
                guard chosen != cloudProvider else { return }
                select { cloudProvider = chosen }
            }
        )) {
            if cloudProvider == nil { Text("Choose a service").tag(Provider?.none) }
            ForEach(Provider.offered.filter { !$0.isOnDevice }, id: \.self) { option in
                Text(option.displayName).tag(Provider?.some(option))
            }
        }
        if let cloudProvider {
            if cloudProvider == .openRouter {
                OpenRouterModelPicker(model: Binding(
                    get: { openRouterDraft ?? settings.openRouterModel },
                    set: { openRouterDraft = $0 }
                ))
                .disabled(saveState == .validating)
            }
            if showingField {
                keyFields(cloudProvider)
            } else {
                setupCaption("Your \(cloudProvider.displayName) key is in this Mac’s Keychain.")
            }
            if let notice = notice(for: saveState) { setupCaption(notice.text, isError: notice.isError) }
            keyLinks(cloudProvider)
            setupCaption(privacyNote(cloudProvider))
        } else {
            setupCaption("You need an API key from the service. It's kept in this Mac's Keychain, and any charges go to your account with them.")
        }
    }

    @ViewBuilder
    private func keyFields(_ service: Provider) -> some View {
        Group {
            if service == .microsoft {
                TextField("Azure resource name", text: $resource)
                    .textFieldStyle(.roundedBorder)
                    .font(JotUI.TypeScale.code)
                if !resource.isEmpty, let resourceProblem { setupCaption(resourceProblem, isError: true) }
            }
            SecureField("Paste your \(service.displayName) API key", text: $key)
                .textFieldStyle(.roundedBorder)
                .font(JotUI.TypeScale.code)
        }
        .disabled(saveState == .validating)
    }

    private func keyLinks(_ service: Provider) -> some View {
        HStack(spacing: JotUI.Spacing.m) {
            if showingField, let page = service.keyPage {
                Link("Get a \(service.displayName) key", destination: page).jotFont(.labelSmall)
            }
            if saveState == .savedUnverified || saveState == .savedLookupRefused {
                SecondaryButton(title: "Check again") { save() }
            }
            if stored, saveState != .validating {
                SecondaryButton(title: replacing ? "Keep the saved key" : "Use a different key") {
                    replacing.toggle()
                    key = ""
                    resource = SettingsStore().microsoftResource
                    saveState = .idle
                }
            }
        }
    }

    /// Recipients as listed in docs/PRIVACY.md and Settings.
    private func privacyNote(_ service: Provider) -> String {
        if service == .gemini {
            return "The key is stored in Keychain. Key checks, recordings and language hints go to \(settings.geminiConfig.destination)."
        }
        let recipient = switch service {
        case .microsoft: "your Azure resource"
        case .xai: "xAI"
        case .openRouter: "OpenRouter, then to the provider serving your model"
        default: service.displayName
        }
        return "Recordings go to \(recipient). Saving checks the key and stores it in Keychain."
    }

    private func notice(for state: SaveState) -> (text: String, isError: Bool)? {
        let config = settings.geminiConfig
        return switch state {
        case .idle, .validating: nil
        case .rejected(let message): (message, true)
        case .saveFailed: ("Couldn't save to your Mac's Keychain. Try again.", true)
        case .savedUnverified:
            ("Key saved. We couldn’t verify it. Check again or continue to try it with your first dictation.", false)
        case .savedLookupRefused:
            ("Key saved. \(config.destination) refused the lookup for \(config.transcribeModel). Check the model in Advanced. Transcription hasn’t been tested.", true)
        }
    }

    /// A refusal is about the text that was sent, not what is typed since.
    private func clearRefusal() {
        switch saveState {
        case .rejected, .saveFailed: saveState = .idle
        case .idle, .validating, .savedUnverified, .savedLookupRefused: break
        }
    }

    private func cancelCheck() {
        saveTask?.cancel()
        saveTask = nil
        if saveState == .validating { saveState = .idle }
    }

    private func accept(_ pending: ProviderKeyCheck) -> Bool {
        if pending.isCurrent { return true }
        key = ""
        saveState = .idle
        return false
    }

    private func save() {
        guard isCurrent(), saveState != .validating, let chosen = cloudProvider, let account = chosen.keychainAccount else { return }
        let candidate = cleanedKey
        if let problem = APIKeyText.problem(candidate) {
            saveState = .rejected(problem)
            return
        }
        saveState = .validating
        let azureResource = resource
        let pending = ProviderKeyCheck(chosen, account: account)
        saveTask = Task {
            defer { pending.finish() }
            guard !Task.isCancelled, isCurrent(), accept(pending) else { return }
            let check = await pending.validate(candidate, microsoftResource: azureResource)
            guard !Task.isCancelled, isCurrent() else { return }
            guard accept(pending) else { return }
            if case .rejected(let detail) = check {
                // "Check again" can refuse a key that was already saved: show the field.
                replacing = true
                let unchanged = settings.hasKey(account) ? " Your saved key is unchanged." : ""
                saveState = .rejected(pending.rejection(detail) + unchanged)
                return
            }
            var lookupRefused = false
            if let config = pending.gemini, check == .valid {
                lookupRefused = await GeminiClient(apiKey: { candidate }).modelAccessDenied(
                    model: config.transcribeModel, endpoint: config.endpoint
                )
            }
            // Nothing below awaits, so a cancelled check saves nothing at all.
            guard !Task.isCancelled, isCurrent() else { return }
            guard accept(pending) else { return }
            guard KeychainStore.saveAPIKey(candidate, account: account) else {
                saveState = .saveFailed
                return
            }
            // Save the resource with the key, not before a rejected check.
            if chosen == .microsoft { SettingsStore().setMicrosoftResource(azureResource) }
            guard commit() else {
                saveState = .idle
                return
            }
            replacing = false
            // Both warnings need reading, so Continue is the user's call.
            if lookupRefused {
                saveState = .savedLookupRefused
            } else if check == .unreachable {
                saveState = .savedUnverified
            } else {
                saveState = .idle
                onNext()
            }
        }
    }
}

// MARK: - Pieces

private struct PlaceCard: View {
    let symbol: String
    let title: String
    let detail: String
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: JotUI.Radius.medium, style: .continuous)
        Button(action: action) {
            VStack(alignment: .leading, spacing: JotUI.Spacing.xxs) {
                HStack(spacing: JotUI.Spacing.xs) {
                    Image(systemName: symbol)
                        .font(.system(size: JotUI.SetupService.choiceIcon))
                        .foregroundStyle(selected ? JotUI.Colors.voice : JotUI.Colors.onSurfaceVariant)
                    Text(title)
                        .jotFont(.body)
                        .foregroundStyle(JotUI.Colors.onSurface)
                    Spacer(minLength: 0)
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: JotUI.SetupService.choiceIcon))
                        .foregroundStyle(selected ? JotUI.Colors.voice : JotUI.Colors.outline)
                }
                setupCaption(detail)
            }
            .padding(JotUI.Spacing.s)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(
                selected ? JotUI.Colors.voice : JotUI.Colors.outlineVariant,
                lineWidth: selected ? JotUI.Settings.selectedCardBorder : JotUI.Settings.cardBorder
            ))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(JotMotion.fastEffects, value: hovering)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityHint(detail)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, action)
    }

    private var fill: Color {
        if selected { return JotUI.Colors.voice.opacity(JotUI.SetupService.selectedTint) }
        return hovering ? Color.primary.opacity(JotUI.StateLayer.hover) : JotUI.Colors.surface
    }
}

private struct ServiceHeader: View {
    let provider: SettingsStore.TranscriptionProvider
    let detail: String

    var body: some View {
        HStack(spacing: JotUI.Spacing.s) {
            IconTile(symbol: provider.symbol, color: provider.tint)
            VStack(alignment: .leading, spacing: JotUI.Settings.lineGap) {
                Text(provider == .gguf ? "Open models" : provider.displayName)
                    .jotFont(.body)
                    .foregroundStyle(JotUI.Colors.onSurface)
                setupCaption(detail)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ReadyLabel: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Label(text, systemImage: "checkmark.circle.fill")
            .jotFont(.label)
            .foregroundStyle(JotUI.Colors.success)
    }
}
