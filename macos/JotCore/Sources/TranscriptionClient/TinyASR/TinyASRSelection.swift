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

/// TinyASR C API 10 accepts exactly one native code per recording. A
/// prefix can resolve to another script (tinyasr src/lib.rs, 2026-12-30).
public struct TinyASRSelection: Equatable, Sendable {
    public let pack: TinyASRCatalog.Pack
    public let language: String
    public var packID: String { pack.id }
    public var modelID: String { "tinyasr/\(packID)/\(language)" }

    public init?(packID: String, language: String) {
        guard let pack = TinyASRCatalog.packs.first(where: { $0.id == packID }),
              pack.languages.contains(language) else { return nil }
        self.pack = pack
        self.language = language
    }

    public var displayName: String {
        // A few native variant names are not locale identifiers.
        let locale = Locale.current
        let identifier = switch language {
        case "no-Bokmål": "nb"
        case "no-Nynorsk": "nn"
        case "ku-Sorani": "ckb"
        default: language
        }
        if let name = locale.localizedString(forIdentifier: identifier) { return name }
        let base = String(language.prefix { $0 != "-" && $0 != "_" })
        guard let name = locale.localizedString(forLanguageCode: base) else { return language }
        return "\(name) (\(language))"
    }

    var spokenLanguages: SpokenLanguages {
        // Only constrain scripts that the existing plausibility filter
        // recognizes unambiguously. Latin names always remain admissible.
        switch language {
        case "zh-Hans", "zh-Hant": return SpokenLanguages(["zh"])
        case "sr_latn": return SpokenLanguages(["en"])
        default:
            guard SpokenLanguages.catalog.contains(where: { $0.code == language }) else { return .automatic }
            return SpokenLanguages([language])
        }
    }
}
