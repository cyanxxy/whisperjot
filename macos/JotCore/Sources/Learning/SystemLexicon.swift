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

/// The system spelling dictionary as EditLearner's "is this an ordinary word"
/// test. Local: NSSpellChecker answers from the dictionaries on this Mac.
///
/// It is handed lowercased words, so it accepts "meeting" and "claude" but
/// rejects "kubernetes" and "github" — words it only knows capitalised are
/// proper nouns and brands, which are exactly what the dictionary is for.
public enum SystemLexicon {
    /// Bounded main-actor cache so repeated lookups of everyday words across
    /// screen-context scans and edit checks avoid repeated AppleSpell XPC round trips.
    @MainActor
    private static var cache: [String: Bool] = [:]
    private static let maxCacheEntries = 2_048

    public static let isOrdinaryWord: @Sendable (String) -> Bool = { word in
        // The learner runs on the main actor, where NSSpellChecker lives. Off
        // it, answer "ordinary" — which learns nothing — rather than guess.
        guard Thread.isMainThread else { return true }
        return MainActor.assumeIsolated {
            if let cached = cache[word] { return cached }
            let misspelled = NSSpellChecker.shared.checkSpelling(
                of: word, startingAt: 0, language: nil, wrap: false,
                inSpellDocumentWithTag: 0, wordCount: nil
            )
            let ordinary = misspelled.location == NSNotFound
            if cache.count >= maxCacheEntries { cache.removeAll(keepingCapacity: true) }
            cache[word] = ordinary
            return ordinary
        }
    }
}
