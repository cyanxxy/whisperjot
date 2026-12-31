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

extension SettingsStore.TranscriptionProvider {
    /// Gemini and OpenRouter return local guidance. Never show a server's own text.
    func rejection(_ detail: String?) -> String {
        if let detail, self == .gemini || self == .openRouter { return detail }
        return self == .microsoft
            ? "Microsoft didn’t accept that key for this resource. Check both and try again."
            : "\(displayName) didn’t accept that key. Check it and try again."
    }

    /// What a check that stored nothing left in place.
    var unchangedCredential: String {
        self == .microsoft ? " Your saved resource and key are unchanged." : " Your saved key is unchanged."
    }
}
