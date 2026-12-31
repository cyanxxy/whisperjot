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

import Foundation

/// An API key as pasted, made into one that can be sent.
public enum APIKeyText {
    private static let quotes = CharacterSet(charactersIn: "\"'`\u{201C}\u{201D}\u{2018}\u{2019}")
    private static let scheme = "bearer "

    /// The key without what a copy brings along: spaces and line breaks
    /// anywhere in it, invisible characters, quotes round it, a "Bearer "
    /// before it. None of these is ever part of a key, and any of them makes a
    /// good one fail.
    public static func clean(_ pasted: String) -> String {
        var text = keeping(pasted) { $0.properties.isWhitespace || !isInvisible($0) }
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: quotes)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix(scheme) { text = String(text.dropFirst(scheme.count)) }
        return keeping(text) { !$0.properties.isWhitespace }
    }

    /// Why a cleaned key cannot be one, or nil. A key travels in an HTTP
    /// header, which carries only ASCII; anything else could not even be sent.
    public static func problem(_ key: String) -> String? {
        if key.isEmpty { return "Paste a key first." }
        return key.unicodeScalars.allSatisfy(\.isASCII)
            ? nil
            : "That has characters no API key has. Copy the key again from where you made it."
    }

    /// Validate again at dispatch. A previously saved credential may
    /// predate the paste cleanup or have changed outside the app.
    static func headerValue(_ raw: String?) -> String? {
        guard let key = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        return key
    }

    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .format || scalar.properties.generalCategory == .control
    }

    private static func keeping(_ text: String, _ keep: (Unicode.Scalar) -> Bool) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter(keep)))
    }
}
