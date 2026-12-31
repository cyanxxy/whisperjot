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
#if JOT_TINYASR
import CTinyASR
#endif

/// tinyasr.h and src/ffi.rs at c2e03f2, checked 2026-12-30. A file
/// borrows its model until freed. No suspension points between loading
/// and freeing the file, so unload and a second run cannot interleave.
public actor TinyASRRuntime {
    public static let shared = TinyASRRuntime()
    /// Who may decode or prewarm next.
    static let turn = LocalTurn()

    public nonisolated static var isAvailable: Bool {
        #if JOT_TINYASR
        supports(version: tinyasr_version())
        #else
        false
        #endif
    }

    nonisolated static func supports(version: UInt32) -> Bool { version == 10 }

    public nonisolated static func prewarmIfSelected() {
        guard isAvailable else { return }
        guard SettingsStore().transcriptionProvider == .tinyASR else {
            Task.detached(priority: .utility) { await shared.unload() }
            return
        }
        Task.detached(priority: .userInitiated) { await turn.warmUp { await shared.prewarm() } }
    }

    private func prewarm() {
        #if JOT_TINYASR
        let settings = SettingsStore()
        guard settings.transcriptionProvider == .tinyASR, let selection = settings.tinyASRSelection,
              TinyASRCatalog.isInstalled(selection.pack) else {
            unload()
            return
        }
        do {
            _ = try load(selection.pack)
            lastRun = .now
        } catch {
            // Foreground loading reports any persisting error to History.
            Log.transcription.error("TinyASR prewarm failed")
        }
        #endif
    }

    public func validate(model: URL, vad: URL, languages: [String]) throws {
        #if JOT_TINYASR
        try Task.checkCancellation()
        // Validation uses the staged files, never a cached or previously
        // installed pack. Drop the model before publishing either file.
        _ = try Model(model: model, vad: vad, languages: languages)
        try Task.checkCancellation()
        #else
        throw Self.unavailable
        #endif
    }

    public func unload() {
        #if JOT_TINYASR
        loaded = nil
        lastRun = nil
        #endif
    }

    func unloadIfIdle(after idle: Duration) {
        #if JOT_TINYASR
        guard let lastRun, ContinuousClock.now - lastRun >= idle else { return }
        unload()
        #endif
    }

    private static let unavailable = TranscriptionError.modelUnavailable(
        model: "tinyasr", detail: "This build has no compatible TinyASR runtime"
    )

    #if JOT_TINYASR
    private final class Model {
        let handle: OpaquePointer

        init(model: URL, vad: URL, languages: [String]) throws {
            guard TinyASRRuntime.isAvailable else { throw TinyASRRuntime.unavailable }
            guard let handle = tinyasr_load_file(model.path, vad.path, nil, 0) else {
                throw TranscriptionError.localModel("Could not load TinyASR")
            }
            self.handle = handle
            let count = tinyasr_lang_count(handle)
            guard count == languages.count, (0..<count).allSatisfy({ index in
                guard let name = tinyasr_lang(handle, index) else { return false }
                return String(validatingCString: name) == languages[Int(index)]
            }) else {
                throw TranscriptionError.modelUnavailable(
                    model: "tinyasr", detail: "The language pack does not match the catalog"
                )
            }
        }

        deinit { tinyasr_free(handle) }
    }

    private var loaded: (id: String, model: Model)?
    private var lastRun: ContinuousClock.Instant?
    private let files: @Sendable (TinyASRCatalog.Pack) throws -> (model: URL, vad: URL)

    init(files: @escaping @Sendable (TinyASRCatalog.Pack) throws -> (model: URL, vad: URL) = TinyASRCatalog.verifiedFiles) {
        self.files = files
    }

    private func load(_ pack: TinyASRCatalog.Pack) throws -> Model {
        if let loaded, loaded.id == pack.id { return loaded.model }
        unload()
        let paths: (model: URL, vad: URL)
        do {
            paths = try files(pack)
        } catch {
            try Task.checkCancellation()
            throw TranscriptionError.modelUnavailable(
                model: pack.id, detail: "Download the TinyASR pack again in Settings → Transcription"
            )
        }
        try Task.checkCancellation()
        let model = try Model(model: paths.model, vad: paths.vad, languages: pack.languages)
        loaded = (pack.id, model)
        return model
    }
    #endif

    func transcribe(cafURL: URL, selection: TinyASRSelection, until deadline: ContinuousClock.Instant) throws -> EngineTranscript {
        #if JOT_TINYASR
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw TinyASRFile.timedOut }
        let model = try load(selection.pack)
        defer { lastRun = .now }
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw TinyASRFile.timedOut }
        guard let file = tinyasr_file_new(model.handle, selection.language, 4, nil, 0) else {
            throw TranscriptionError.localModel("Could not start TinyASR")
        }
        defer { tinyasr_file_free(file) }
        guard let language = tinyasr_file_lang(file), String(validatingCString: language) == selection.language else {
            throw TranscriptionError.modelUnavailable(model: selection.modelID, detail: "Choose a language for this pack")
        }
        return try TinyASRFile.decode(
            cafURL: cafURL,
            expired: { ContinuousClock.now >= deadline },
            push: { tinyasr_file_push(file, $0.baseAddress, $0.count) },
            finish: { tinyasr_file_finish(file) },
            next: {
                guard let piece = tinyasr_file_next(file) else { return nil }
                // Rust reuses the buffer on the very next call.
                return Data(bytes: piece, count: strlen(piece))
            }
        )
        #else
        throw Self.unavailable
        #endif
    }
}

enum TinyASRFile {
    static let timedOut = TranscriptionError.localModel("TinyASR reached its time limit")

    private struct Word: Decodable {
        let text: String
        let join: Bool

        private enum CodingKeys: CodingKey { case text, join }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            text = try fields.decode(String.self, forKey: .text)
            join = fields.contains(.join) ? try fields.decode(Bool.self, forKey: .join) : false
        }
    }

    static func decode(
        cafURL: URL,
        expired: () -> Bool,
        push: (UnsafeBufferPointer<Float>) -> Void,
        finish: () -> Void,
        next: () -> Data?
    ) throws -> EngineTranscript {
        var text = ""
        let decoder = JSONDecoder()

        func checkBudget() throws {
            try Task.checkCancellation()
            if expired() { throw timedOut }
        }

        func drain() throws {
            // Empty arrays are pieces. Only NULL after finish means EOF,
            // even if file_progress is below one on a partial silent frame.
            while true {
                try checkBudget()
                let piece = next()
                try checkBudget()
                guard let piece else { return }
                guard String(validating: piece, as: UTF8.self) != nil,
                      let words = try? decoder.decode([Word].self, from: piece) else {
                    throw TranscriptionError.localModel("Invalid TinyASR response")
                }
                for word in words where !word.text.isEmpty {
                    if !word.join && !text.isEmpty { text += " " }
                    text += word.text
                }
            }
        }

        do {
            try checkBudget()
            try CaptureSamples.read(cafURL) { samples in
                try checkBudget()
                push(samples)
                try drain()
            }
            try checkBudget()
            finish()
            try drain()
            return EngineTranscript(text: text)
        } catch {
            try Task.checkCancellation()
            if error is CancellationError { throw error }
            guard text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return EngineTranscript(text: text, isPartial: true)
            }
            if let error = error as? TranscriptionError { throw error }
            throw TranscriptionError.localModel("TinyASR could not read the recording")
        }
    }
}
