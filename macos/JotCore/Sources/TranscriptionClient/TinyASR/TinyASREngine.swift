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

/// A request owns the user's pack and language even if Settings changes
/// while the file is being decoded.
public struct TinyASREngine: TranscriptionEngine {
    public let selection: TinyASRSelection?
    /// Whose request this is: a saved recording gives way to a dictation.
    var context: DictationContext?

    public init(selection: TinyASRSelection?) {
        self.selection = selection
    }

    public var modelID: String { selection?.modelID ?? "tinyasr" }
    public var answersTheSameTwice: Bool { true }

    public func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        try await transcript(cafURL: cafURL, keywords: keywords, deadline: deadline).text
    }

    public func transcript(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> EngineTranscript {
        try Task.checkCancellation()
        guard TinyASRRuntime.isAvailable, let selection, TinyASRCatalog.isInstalled(selection.pack) else {
            throw TranscriptionError.modelUnavailable(
                model: modelID, detail: "Check the TinyASR language and download in Settings → Transcription"
            )
        }
        let result = try await TinyASRRuntime.turn.transcript(
            of: cafURL, context: context, errorPrefix: "tinyasr", artifactLabel: modelID, deadline: deadline
        ) { until in
            // Leave headroom for the last blocking call to return a partial
            // result before the hard deadline cancels the entire operation.
            try await TinyASRRuntime.shared.transcribe(
                cafURL: cafURL, selection: selection, until: until - .seconds(min(1, deadline / 4))
            )
        }
        try Task.checkCancellation()
        guard !result.text.isEmpty else { throw TranscriptionError.emptyTranscript }
        return result
    }
}
