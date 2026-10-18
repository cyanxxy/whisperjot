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

import FluidAudio
import Foundation

/// NVIDIA Parakeet TDT 0.6B v3 (CC-BY-4.0 weights), run on this Mac's Neural
/// Engine through FluidAudio's CoreML port. Against FluidAudio v0.17.7's
/// source, not its README, whose samples no longer match the API.
///
/// The one network use is the download (Hugging Face,
/// `FluidInference/parakeet-tdt-0.6b-v3-coreml`, about 480 MB), started by
/// the user in Settings. After that, transcription never leaves the Mac:
/// models are only ever loaded when they are already on disk, and loading
/// from disk does not touch the network.
public enum ParakeetModel {
    public static let modelID = "parakeet-tdt-0.6b-v3"
    public static let downloadSize = "about 480 MB"
    static let version: AsrModelVersion = .v3

    static var directory: URL { AsrModels.defaultCacheDirectory(for: version) }

    public static var isInstalled: Bool {
        AsrModels.modelsExist(at: directory, version: version)
    }

    /// Downloads (and compiles) the model. `progress` gets 0…1 on an
    /// unspecified queue. Posts the same notification as a saved key, so the
    /// menu bar and the retry queue react to the model arriving like one.
    public static func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        try await AsrModels.download(version: version, progressHandler: { progress($0.fractionCompleted) })
        Log.transcription.info("Parakeet model downloaded")
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "apiKey")
    }

    public static func remove() {
        try? FileManager.default.removeItem(at: directory)
        Task { await ParakeetRuntime.shared.unload() }
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "apiKey")
    }
}

/// The loaded model, kept for the life of the process: loading compiles the
/// CoreML bundles, which is seconds the first time and must not be paid per
/// dictation. One manager, because `AsrManager` serializes its calls anyway.
actor ParakeetRuntime {
    static let shared = ParakeetRuntime()

    private var manager: AsrManager?

    func transcribe(_ cafURL: URL) async throws -> String {
        let manager = try await loaded()
        // A fresh decoder state per clip: state carried over would continue
        // the previous dictation's sentence.
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(cafURL, decoderState: &state)
        return result.text
    }

    private func loaded() async throws -> AsrManager {
        if let manager { return manager }
        let models = try await AsrModels.load(from: ParakeetModel.directory, version: ParakeetModel.version)
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        self.manager = manager
        return manager
    }

    func unload() {
        manager = nil
    }
}

/// Parakeet as an engine. It reads the capture CAF itself (16 kHz mono, which
/// is the model's own rate). The Dictionary is not applied by the model —
/// FluidAudio's vocabulary boosting needs a second, separate model — but the
/// Dictionary's replacement rules still run on the text, as on every path.
public struct ParakeetEngine: TranscriptionEngine {
    public init() {}

    public var modelID: String { ParakeetModel.modelID }

    public func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        guard ParakeetModel.isInstalled else {
            // Kept, not failed: the recording waits for the download.
            throw TranscriptionError.modelUnavailable(
                model: modelID, detail: "Download the Parakeet model in Settings → Transcription"
            )
        }
        do {
            return try await ParakeetRuntime.shared.transcribe(cafURL)
        } catch let error as TranscriptionError {
            throw error
        } catch {
            // Retryable once, then queued: a local failure says nothing
            // permanent about this audio.
            throw TranscriptionError.network("parakeet: \(error.localizedDescription)")
        }
    }
}
