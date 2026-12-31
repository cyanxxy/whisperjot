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
#if JOT_GGUF
import CTranscribe
#endif

/// Whether this build can run GGUF models, and what it is running them on.
///
/// The native library is optional (`Package.swift` explains why), so every
/// caller asks here rather than assuming. In a build without it, `isAvailable`
/// is false and nothing else in this type does anything — which is also what
/// a GGUF transcription service checks before offering itself.
public enum TranscribeNative {

    #if JOT_GGUF
    public static let isAvailable = true
    #else
    public static let isAvailable = false
    #endif

    /// The library's own version string, for the log and the About pane. nil
    /// in a build without it.
    public static var version: String? {
        #if JOT_GGUF
        return transcribe_version().map { String(cString: $0) }
        #else
        return nil
        #endif
    }

    public static var commit: String? {
        #if JOT_GGUF
        return transcribe_version_commit().map { String(cString: $0) }
        #else
        return nil
        #endif
    }

    /// One compute device the library can run a model on.
    public struct Device: Equatable, Sendable {
        /// "metal", "cpu", …
        public var kind: String
        public var name: String
    }

    /// Brings up the backends once per process and reports what they offer.
    ///
    /// Called before any model load. ggml registers its backends globally and
    /// initialising twice is wasted work, so this is latched — and because a
    /// Metal device comes up here, it is deliberately NOT on a launch path:
    /// the first GGUF dictation pays for it, the way the Core ML load does.
    @discardableResult
    public static func start() -> [Device] {
        #if JOT_GGUF
        return startOnce
        #else
        return []
        #endif
    }

    #if JOT_GGUF
    private static let startOnce: [Device] = {
        // ggml switches its Metal tensor kernels on by itself for GPUs named
        // M5, M6, A19 or A20 (`ggml-metal-device.m`, at the pinned revision and
        // on `main`, read 2026-11-25), and Hex has a report of every GGUF
        // model coming back empty or garbled there until this was set
        // (anomalyco/hex#1965). Older Macs never take that path, so it changes
        // nothing for them. Read once, when the Metal device comes up below.
        setenv("GGML_METAL_TENSOR_DISABLE", "1", 1)
        let status = transcribe_init_backends_default()
        guard status == TRANSCRIBE_OK else {
            Log.transcription.error(
                "transcribe.cpp backends failed to start: \(statusText(status), privacy: .public)"
            )
            return []
        }
        var devices: [Device] = []
        for index in 0..<Int(transcribe_device_count()) {
            guard let device = transcribe_device_get(Int32(index)) else { continue }
            var info = transcribe_device_info()
            transcribe_device_info_init(&info)
            guard transcribe_device_get_info(device, &info) == TRANSCRIBE_OK else { continue }
            devices.append(
                Device(
                    kind: info.kind.map { String(cString: $0) } ?? "",
                    name: info.name.map { String(cString: $0) } ?? ""
                )
            )
        }
        Log.transcription.info(
            "transcribe.cpp \(version ?? "?", privacy: .public) devices: \(devices.map(\.kind).joined(separator: ", "), privacy: .public)"
        )
        return devices
    }()

    /// The library's own words for a status code, so a failure reads as
    /// something rather than a number.
    static func statusText(_ status: transcribe_status) -> String {
        transcribe_status_string(Int32(status.rawValue)).map { String(cString: $0) }
            ?? "status \(status.rawValue)"
    }
    #endif

    /// The GGUF half of `ParakeetModel.prewarmIfSelected`, called at the same
    /// moments: loads the chosen model when GGUF is the transcription service
    /// — at key-down that is while the user is still speaking, which is what
    /// makes giving the model back when idle affordable — and releases it
    /// when another service is chosen.
    public static func prewarmIfSelected() {
        guard isAvailable else { return }
        let settings = SettingsStore()
        guard settings.transcriptionProvider == .gguf else {
            Task.detached(priority: .utility) { await GGUFRuntime.shared.unload() }
            return
        }
        guard let artifact = settings.ggufModel, GGUFCatalog.isInstalled(artifact) else { return }
        Task.detached(priority: .userInitiated) {
            await GGUFRuntime.turn.warmUp {
                do {
                    try await GGUFRuntime.shared.prewarm(artifact)
                } catch {
                    Log.transcription.error("\(artifact.id, privacy: .public) prewarm failed: \(String(describing: error), privacy: .public)")
                }
            }
        }
    }

    /// Lets go of whatever GGUF model is loaded, freeing its Metal buffers.
    ///
    /// The app calls this while quitting: ggml's Metal teardown asserts its
    /// residency sets are empty, so a resident model aborts the process on
    /// the way out (`AppDelegate.applicationWillTerminate` has the detail).
    /// A no-op in a build without the runtime, and safe to call when nothing
    /// is loaded.
    public static func releaseModel() async {
        await GGUFRuntime.shared.unload()
    }

    /// Whether a Metal device is available — the only backend worth running
    /// these models on here. A build that finds only a CPU device can still
    /// transcribe, far more slowly, which is a decision for the caller.
    public static var hasMetal: Bool {
        start().contains { $0.kind == "metal" }
    }
}
