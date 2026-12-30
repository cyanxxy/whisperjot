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
import JotCore

extension GeminiConfig {
    /// Never show URL credentials or query parameters in notices.
    var destination: String {
        guard let host = endpoint.host else { return "the configured Gemini endpoint" }
        return host + (endpoint.port.map { ":\($0)" } ?? "")
    }
}

/// A key entered in either window belongs to the destination shown at Save.
/// Gemini models.list and OpenRouter's current-key API (2026-12-30) check
/// the credential only. Neither request verifies paid transcription access.
@MainActor
struct ProviderKeyCheck {
    private let provider: SettingsStore.TranscriptionProvider
    let gemini: GeminiConfig?
    private let originalProvider = SettingsStore().onboardingProvider
    private let pending: KeychainStore.PendingSave
    private let account: KeychainStore.Account
    private let version: UUID

    init(_ provider: SettingsStore.TranscriptionProvider, account: KeychainStore.Account) {
        self.provider = provider
        self.account = account
        gemini = provider == .gemini ? SettingsStore().geminiConfig : nil
        version = KeychainStore.credentialVersion(for: account)
        pending = KeychainStore.PendingSave(for: account)
    }

    var isCurrent: Bool {
        let store = SettingsStore()
        return pending.isCurrent && originalProvider == store.onboardingProvider
            && version == KeychainStore.credentialVersion(for: account)
            && (gemini == nil || gemini == store.geminiConfig)
    }

    func finish() { pending.finish() }

    func validate(_ key: String, microsoftResource: String) async -> GeminiClient.KeyCheck {
        if let gemini {
            return await GeminiClient(apiKey: { key }).validateKey(endpoint: gemini.endpoint)
        }
        return await ProviderServices.validate(provider, key: key, microsoftResource: microsoftResource)
    }

    func rejection(_ detail: String?) -> String {
        // These engines return local guidance, never the server's error text.
        if let detail, provider == .gemini || provider == .openRouter { return detail }
        return "\(provider.displayName) didn’t accept that key. Check it and try again."
    }
}
