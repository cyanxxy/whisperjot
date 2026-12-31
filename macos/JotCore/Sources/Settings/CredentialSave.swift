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

/// One press of Save for a service's key, in Settings or in setup.
///
/// The typed key, and for Microsoft the resource it belongs to, are checked
/// together and stored together: an Azure resource key authenticates requests
/// to its own resource (Microsoft Learn, "Authenticate requests", checked
/// 2026-12-31), so half of a new pair breaks a working one. Until that moment
/// nothing the app uses has changed, and a check that finishes after the user
/// changed their mind stores nothing.
@MainActor
public final class CredentialSave {
    public typealias Provider = SettingsStore.TranscriptionProvider

    public struct Draft: Equatable, Sendable {
        public var provider: Provider
        /// nil checks the key already saved, for correcting only the resource.
        public var key: String?
        public var resource: String

        public init(provider: Provider, key: String?, resource: String = "") {
            self.provider = provider
            self.key = key
            self.resource = resource.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        /// Whether there is anything here to check.
        @MainActor public var canSave: Bool {
            guard provider == .microsoft else { return key != nil }
            guard Microsoft.resourceNameProblem(resource) == nil else { return false }
            return key != nil
                || (KeychainStore.hasKey(.microsoft) && resource != SettingsStore().microsoftResource)
        }
    }

    public enum Outcome: Equatable, Sendable {
        case verified
        /// Stored, but the service gave no answer.
        case unverified
        /// Stored; Gemini refused to look up the configured model.
        case modelRefused
        /// Nothing below here was stored.
        case rejected(String?)
        case savedKeyUnreadable
        case notStored
        /// Cancelled, or overtaken by a later choice.
        case superseded
    }

    /// Where the pair lives and who checks it; tests script it.
    struct Vault {
        var provider: @MainActor () -> Provider? = { SettingsStore.chosenProvider() }
        var gemini: @MainActor () -> GeminiConfig = { SettingsStore().geminiConfig }
        var resource: @MainActor () -> String = { SettingsStore().microsoftResource }
        var version: @MainActor (KeychainStore.Account) -> UUID = { KeychainStore.credentialVersion(for: $0) }
        /// Off the main actor: the first read of a launch can raise a dialog.
        var savedKey: @Sendable (KeychainStore.Account) async -> String? = { account in
            await Task.detached { KeychainStore.loadAPIKey(account) }.value
        }
        var storeKey: @MainActor (String, KeychainStore.Account) -> Bool = {
            KeychainStore.saveAPIKey($0, account: $1, notify: false)
        }
        var storeResource: @MainActor (String) -> Void = { SettingsStore().setMicrosoftResource($0, notify: false) }
        var announceKey: @MainActor (KeychainStore.Account) -> Void = { KeychainStore.announceKeyChange($0) }
        var announceResource: @MainActor () -> Void = {
            NotificationCenter.default.post(name: .gtSettingDidChange, object: "microsoftResourceReady")
        }
        var validate: @Sendable (Provider, String, String, GeminiConfig?) async -> GeminiClient.KeyCheck = {
            provider, key, resource, gemini in
            if let gemini { return await GeminiClient(apiKey: { key }).validateKey(endpoint: gemini.endpoint) }
            return await ProviderServices.validate(provider, key: key, microsoftResource: resource)
        }
        var modelRefused: @Sendable (String, GeminiConfig) async -> Bool = { key, config in
            await GeminiClient(apiKey: { key }).modelAccessDenied(model: config.transcribeModel, endpoint: config.endpoint)
        }
    }

    private let draft: Draft
    private let account: KeychainStore.Account
    private let vault: Vault
    private let pending: KeychainStore.PendingSave
    // What was in force when Save was pressed. A later setting always wins.
    private let provider: Provider?
    private let gemini: GeminiConfig?
    private let resource: String
    private let version: UUID

    /// nil for a service without a key.
    public convenience init?(_ draft: Draft) { self.init(draft, vault: Vault()) }

    init?(_ draft: Draft, vault: Vault) {
        guard let account = draft.provider.keychainAccount else { return nil }
        self.draft = draft
        self.account = account
        self.vault = vault
        provider = vault.provider()
        gemini = draft.provider == .gemini ? vault.gemini() : nil
        resource = vault.resource()
        version = vault.version(account)
        pending = KeychainStore.PendingSave(for: account)
    }

    /// - Parameters:
    ///   - checksModel: also ask Gemini whether the key may use the model.
    ///   - isWanted: the fields still hold this draft and its page is open.
    public func run(checksModel: Bool = false, isWanted: @MainActor () -> Bool) async -> Outcome {
        defer { pending.finish() }
        guard isCurrent, isWanted() else { return .superseded }
        let typed = draft.key
        let saved = typed == nil ? await vault.savedKey(account) : nil
        guard isCurrent, isWanted() else { return .superseded }
        guard let key = typed ?? saved else { return .savedKeyUnreadable }
        let check = await vault.validate(draft.provider, key, draft.resource, gemini)
        guard isCurrent, isWanted() else { return .superseded }
        if case .rejected(let detail) = check { return .rejected(detail) }
        var refused = false
        if checksModel, check == .valid, let gemini { refused = await vault.modelRefused(key, gemini) }
        guard isCurrent, isWanted() else { return .superseded }
        // Nothing below awaits: no request can start between the halves.
        guard store() else { return .notStored }
        return refused ? .modelRefused : check == .valid ? .verified : .unverified
    }

    private var isCurrent: Bool {
        !Task.isCancelled && pending.isCurrent && provider == vault.provider()
            && version == vault.version(account)
            && (gemini == nil || gemini == vault.gemini())
            && (draft.provider != .microsoft || resource == vault.resource())
    }

    /// The key first: only the Keychain can refuse, and a refusal must leave
    /// the resource alone. One announcement, once both are in place.
    private func store() -> Bool {
        if let key = draft.key, !vault.storeKey(key, account) { return false }
        if draft.provider == .microsoft, draft.resource != resource {
            vault.storeResource(draft.resource)
            vault.announceResource()
        } else if draft.key != nil {
            vault.announceKey(account)
        }
        return true
    }
}
