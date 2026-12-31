// Copyright 2026 Mansour Damanpak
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

import Foundation

/// The only part of a request a menu diagnosis needs. No key bytes,
/// transcript, screen hints or editor identity cross this boundary.
public struct ServiceRequest: Equatable, Sendable {
    public let provider: SettingsStore.TranscriptionProvider
    let configuration: String
    let credentialVersion: UUID?
}

public enum ServiceReply: Equatable, Sendable {
    case words, auth, modelAccess

    public init?(_ state: DictationState) {
        switch state {
        case .failed(.auth): self = .auth
        case .failed(.modelAccess): self = .modelAccess
        case .done(.inserted), .done(.copiedToClipboard), .done(.awaitingChip), .done(.heldForSecureField):
            self = .words
        default: return nil
        }
    }

    init?(rejection: Error) {
        switch rejection as? TranscriptionError {
        case .auth: self = .auth
        case .modelUnavailable: self = .modelAccess
        default: return nil
        }
    }

    var problem: DictationFailure? {
        switch self {
        case .words: nil
        case .auth: .auth
        case .modelAccess: .modelAccess
        }
    }
}

/// Decides which settings changes fix the service in use.
///
/// A fix clears the error the menu is holding and lets waiting recordings go.
/// Anything else must do neither: a key for another service or a vocabulary
/// download says nothing about the key that was just refused. A fix that
/// arrives before its service is usable (a language still being checked, a key
/// saved over a batch-only model) is owed until it is.
struct ServiceCorrections {
    typealias Provider = SettingsStore.TranscriptionProvider

    /// The service in use, what it is set to, and whether it could transcribe.
    struct Snapshot: Equatable {
        var provider: Provider?
        var configuration = ""
        /// nil while macOS is still being asked about a language.
        var ready: Bool?
    }

    enum Change: Equatable {
        /// A key was replaced or removed, or an Azure resource with it.
        case credential(Provider)
        /// A model, endpoint, language or download.
        case configuration(Provider)
        /// The choice of service, or something no service depends on.
        case other
    }

    /// Ordered: a later case fixes everything an earlier one does.
    private enum Fix: Int { case none, model, everything }

    private(set) var last: Snapshot
    private var owed: [Provider: Fix] = [:]
    /// Errors of services the user has switched away from. Switching is not a
    /// fix, so coming back shows them again.
    private var parked: [Provider: DictationFailure] = [:]

    init(_ now: Snapshot) { last = now }

    /// Settings changes can still be queued on the owner when a reply
    /// lands. The held slot belongs to the last processed selection.
    mutating func record(_ reply: ServiceReply, for provider: Provider, problem: inout DictationFailure?) {
        if provider == last.provider {
            problem = reply.problem
        } else {
            parked[provider] = reply.problem
        }
    }

    func visibleProblem(for choice: Provider?, held: DictationFailure?) -> DictationFailure? {
        guard let choice else { return nil }
        return choice == last.provider ? held : parked[choice]
    }

    /// Returns the drain to run, if this change made one worthwhile.
    mutating func apply(
        _ change: Change, now: Snapshot, problem: inout DictationFailure?
    ) -> RetryQueue.DrainTrigger? {
        defer { last = now }
        if now.provider != last.provider {
            if let left = last.provider { parked[left] = problem }
            problem = now.provider.flatMap { parked.removeValue(forKey: $0) }
            if let chosen = now.provider { owe(.none, to: chosen) }
        }
        switch change {
        case .credential(let provider): owe(.everything, to: provider)
        case .configuration(let provider):
            // Removing a model that isn't the chosen one leaves it as it was.
            let unchanged = provider == now.provider && now == last && now.ready == true
            if !unchanged { owe(.model, to: provider) }
        case .other: break
        }
        guard let chosen = now.provider, now.ready == true, let fix = owed.removeValue(forKey: chosen) else { return nil }
        switch fix {
        case .none: break
        case .model: if problem == .modelAccess { problem = nil }
        case .everything: problem = nil
        }
        // A switch changes no credentials. A model edit cannot lift an
        // authentication refusal either, even for an offline queue row.
        guard problem == nil else { return nil }
        return fix == .everything ? .apiKeyChanged : .transcriptionConfigChanged
    }

    private mutating func owe(_ fix: Fix, to provider: Provider) {
        owed[provider] = Fix(rawValue: max(fix.rawValue, owed[provider]?.rawValue ?? 0))
    }
}

/// Follows the chosen service: whether it can transcribe now, and which
/// changes fix it. The app gives it every settings notification and acts on
/// the answers.
@MainActor
public final class ServiceMonitor {
    public typealias Provider = SettingsStore.TranscriptionProvider

    /// What the monitor asks the rest of the app; tests script it.
    struct Sources {
        var provider: @MainActor () -> Provider? = { SettingsStore.chosenProvider() }
        var configuration: @MainActor (Provider) -> String = { SettingsStore().configuration(of: $0) }
        var credentialVersion: @MainActor (Provider) -> UUID? = {
            $0.keychainAccount.map { KeychainStore.credentialVersion(for: $0) }
        }
        /// The second argument is whether Apple Speech has its language.
        var canTranscribe: @MainActor (Provider, Bool) -> Bool = {
            SettingsStore().canTranscribe(with: $0, appleSpeechReady: $1)
        }
        var language: @MainActor () -> Locale = { SettingsStore().appleSpeechLocale ?? .current }
        var languageReady: @Sendable (Locale) async -> Bool = { locale in
            guard AppleSpeech.isAvailable else { return false }
            return await AppleSpeech.languageReady(for: locale)
        }
    }

    /// What one settings change means for the app.
    public struct Reaction: Equatable, Sendable {
        /// The change concerns the service in use, so its status may differ.
        public var concernsService = false
        public var prewarmsLocalModels = false
        public var drain: RetryQueue.DrainTrigger?
    }

    private let sources: Sources
    private var corrections: ServiceCorrections
    private var language: (locale: Locale, ready: Bool)?
    private var languageCheck: Task<Void, Never>?
    /// macOS answered about the language in use. The app passes the held error
    /// back through `languageChecked(problem:)`.
    public var onLanguageChecked: (() -> Void)?

    public convenience init() { self.init(sources: Sources()) }

    init(sources: Sources) {
        self.sources = sources
        corrections = ServiceCorrections(.init())
        corrections = ServiceCorrections(snapshot())
    }

    /// Whether a dictation made now could be transcribed.
    public var isReady: Bool { snapshot().ready == true }

    /// The caller can refresh the menu if the current service was affected.
    /// A late result for replaced credentials or a different model says
    /// nothing about the setup now in use.
    @discardableResult
    public func record(_ reply: ServiceReply, for request: ServiceRequest, problem: inout DictationFailure?) -> Bool {
        guard isCurrent(request) else { return false }
        corrections.record(reply, for: request.provider, problem: &problem)
        return request.provider == sources.provider()
    }

    public func isCurrent(_ request: ServiceRequest) -> Bool {
        request.configuration == sources.configuration(request.provider)
            && request.credentialVersion == sources.credentialVersion(request.provider)
    }

    public func permitsAutomaticRetry(for provider: Provider, held: DictationFailure?) -> Bool {
        sources.provider() == provider && corrections.visibleProblem(for: provider, held: held) == nil
    }

    public func visibleProblem(_ held: DictationFailure?) -> DictationFailure? {
        corrections.visibleProblem(for: sources.provider(), held: held)
    }

    /// - Parameters:
    ///   - key: the notification's object, `account` its Keychain account.
    ///   - problem: the error the menu is holding.
    public func settingChanged(_ key: String?, account: String?, problem: inout DictationFailure?) -> Reaction {
        // The word-spotting model only biases Parakeet. Its arrival fixes nothing.
        if key == "parakeetVocabulary" {
            return Reaction(prewarmsLocalModels: sources.provider() == .parakeet)
        }
        let change = Self.change(key, account: account)
        guard change != .other || key == "transcriptionProvider" else { return Reaction() }
        if key == "transcriptionProvider" || change == .configuration(.appleSpeech) { checkLanguage() }
        let now = snapshot()
        let switched = now.provider != corrections.last.provider
        let provider: Provider? = switch change {
        case .credential(let provider), .configuration(let provider): provider
        case .other: nil
        }
        return Reaction(
            concernsService: switched || (provider != nil && provider == now.provider),
            // Choosing another service is also what releases a local model.
            prewarmsLocalModels: key == "transcriptionProvider" || (provider?.isOnDevice == true && provider == now.provider),
            drain: corrections.apply(change, now: now, problem: &problem)
        )
    }

    /// The framework can be present without the language. Ask again whenever
    /// the user may have changed that, including outside this app.
    public func checkLanguage() {
        languageCheck?.cancel()
        guard sources.provider() == .appleSpeech else {
            language = nil
            languageCheck = nil
            return
        }
        let requested = sources.language()
        languageCheck = Task { [weak self, sources] in
            let ready = await sources.languageReady(requested)
            // A later check replaced this one: its answer is the one to keep.
            guard !Task.isCancelled, let self else { return }
            self.language = (requested, ready)
            self.onLanguageChecked?()
        }
    }

    public func languageChecked(problem: inout DictationFailure?) -> Reaction {
        // The first answer about a language is news, not a change to it.
        let change: ServiceCorrections.Change = corrections.last.ready == nil ? .other : .configuration(.appleSpeech)
        return Reaction(concernsService: true, drain: corrections.apply(change, now: snapshot(), problem: &problem))
    }

    private func snapshot() -> ServiceCorrections.Snapshot {
        guard let provider = sources.provider() else { return .init() }
        let checked = provider == .appleSpeech
            ? language.flatMap { $0.locale == sources.language() ? $0.ready : nil } : true
        return .init(
            provider: provider, configuration: sources.configuration(provider),
            ready: checked.map { sources.canTranscribe(provider, $0) }
        )
    }

    /// The service a notification is about.
    static func change(_ key: String?, account: String?) -> ServiceCorrections.Change {
        guard let key else { return .other }
        switch key {
        case "apiKey":
            return Provider.allCases.first { $0.keychainAccount != nil && $0.keychainAccount?.rawValue == account }
                .map { .credential($0) } ?? .other
        // Azure keys belong to one resource, so a new resource is a new pair.
        case "microsoftResource", "microsoftResourceReady": return .credential(.microsoft)
        case "endpointOverride", "transcribeModelOverride": return .configuration(.gemini)
        case "parakeetVariant", "parakeetModel": return .configuration(.parakeet)
        case "ggufModel": return .configuration(.gguf)
        case "tinyASRSelection", "tinyASRPackInstalled", "tinyASRPackRemoved": return .configuration(.tinyASR)
        case "appleSpeechLocale", "appleSpeechInstalled": return .configuration(.appleSpeech)
        default:
            return Provider.allCases.first { key == SettingsStore.modelOverrideKey($0) }
                .map { .configuration($0) } ?? .other
        }
    }
}

extension DictationContext {
    /// What a click on Retry may send to, or nil until a service is chosen.
    public static func chosenRetrySelection() -> DictationContext? {
        SettingsStore.chosenProvider() == nil ? nil : manualRetrySelection()
    }
}
