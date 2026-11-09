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

import AVFoundation
import XCTest
@testable import JotCore

/// The GGUF engine's contract and the catalog's arithmetic. Running a model
/// needs one downloaded, so that is a probe; what is here runs anywhere.
final class GGUFEngineTests: XCTestCase {

    override func tearDown() {
        for key in ["transcriptionProvider", "ggufModel"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Provider wiring




    // MARK: - The model choice



    /// A downgrade, or a model we dropped, must read as "nothing chosen"
    /// rather than failing a dictation on an id this build cannot resolve.
    func testAnUnknownStoredModelReadsAsNothingChosen() {
        SettingsStore().setGGUFModel("a_model_from_the_future")
        XCTAssertNil(SettingsStore().ggufModel)
    }

    // MARK: - Refusals before anything loads

    func testWithNoModelChosenItRefusesWithoutFailing() async {
        let engine = GGUFEngine(artifact: { nil })
        do {
            _ = try await engine.transcribe(cafURL: URL(fileURLWithPath: "/dev/null"), keywords: [], deadline: 5)
            XCTFail("expected a refusal")
        } catch let error as TranscriptionError {
            // `.modelUnavailable` is KEPT by the coordinator — the recording
            // waits in History. `.network` would spend a retry on nothing.
            guard case .modelUnavailable = error else {
                return XCTFail("expected .modelUnavailable, got \(error)")
            }
        } catch {
            XCTFail("expected a TranscriptionError, got \(error)")
        }
    }

    func testAnUninstalledModelIsModelUnavailableNotAFailure() async throws {
        let artifact = try XCTUnwrap(GGUFCatalog.artifact(id: "gigaam_v3"))
        try XCTSkipIf(GGUFCatalog.isInstalled(artifact), "it is installed on this machine")
        do {
            _ = try await GGUFEngine(artifact: { artifact })
                .transcribe(cafURL: URL(fileURLWithPath: "/dev/null"), keywords: [], deadline: 5)
            XCTFail("expected a refusal")
        } catch let error as TranscriptionError {
            guard case .modelUnavailable = error else {
                return XCTFail("expected .modelUnavailable, got \(error)")
            }
        }
    }

    // MARK: - The catalog

    func testEveryArtifactIsSelfConsistent() {
        XCTAssertFalse(GGUFCatalog.all.isEmpty)
        var ids = Set<String>()
        for artifact in GGUFCatalog.all {
            XCTAssertTrue(ids.insert(artifact.id).inserted, "duplicate id \(artifact.id)")
            XCTAssertEqual(artifact.sha256.count, 64, "\(artifact.id) digest is not SHA-256")
            XCTAssertEqual(
                artifact.sha256.lowercased(), artifact.sha256, "\(artifact.id) digest must be lowercase"
            )
            XCTAssertGreaterThan(artifact.bytes, 0)
            XCTAssertFalse(artifact.architecture.isEmpty)
            XCTAssertFalse(artifact.licence.isEmpty, "\(artifact.id) must credit its licence")
            // A revision must be an immutable commit: a branch would mean a
            // different file tomorrow and a digest that no longer matches.
            XCTAssertEqual(artifact.revision.count, 40, "\(artifact.id) revision is not a commit")
            XCTAssertNotNil(artifact.downloadURL, "\(artifact.id) has no download URL")
        }
    }


    func testRecommendationFollowsTheLanguageLists() {
        // Whisper lists no languages because it covers nearly all of them, so
        // it must be a candidate for anything.
        XCTAssertTrue(GGUFCatalog.recommended(for: "ru").contains { $0.id == "gigaam_v3" })
        XCTAssertTrue(GGUFCatalog.recommended(for: "ru").contains { $0.id == "whisper_large_v3_turbo" })
        XCTAssertFalse(GGUFCatalog.recommended(for: "ru").contains { $0.id == "sensevoice_small" })
        XCTAssertTrue(GGUFCatalog.recommended(for: "he").contains { $0.id == "ivrit_whisper_large_v3_turbo" })
    }

}

/// Opt-in: runs a real GGUF model on Metal.
///
///     JOT_GGUF_PROBE=1 JOT_GGUF_MODEL=sensevoice_small \
///     JOT_LIVE_CLIP=/path/to/speech.caf \
///       swift test --package-path macos/JotCore --filter GGUFEngineProbeTests
final class GGUFEngineProbeTests: XCTestCase {

    override func tearDown() {
        FileLayout.overrideRoot = nil
    }

    private func artifact() throws -> GGUFCatalog.Artifact {
        guard ProcessInfo.processInfo.environment["JOT_GGUF_PROBE"] == "1" else {
            throw XCTSkip("opt-in: set JOT_GGUF_PROBE=1")
        }
        // A test process has no Info.plist, so `AppIdentity.storageFolderName`
        // falls back to "Jot" and the models the APP downloaded (under
        // "WhisperJot") are invisible. Point the probe at the real folder:
        //
        //   JOT_SUPPORT_ROOT="$HOME/Library/Application Support/WhisperJot"
        if let root = ProcessInfo.processInfo.environment["JOT_SUPPORT_ROOT"] {
            FileLayout.overrideRoot = URL(fileURLWithPath: root)
        }
        print("looking for models in \(GGUFCatalog.directory.path)")
        guard TranscribeNative.isAvailable else {
            throw XCTSkip("this build has no GGUF runtime")
        }
        let id = ProcessInfo.processInfo.environment["JOT_GGUF_MODEL"] ?? "sensevoice_small"
        guard let artifact = GGUFCatalog.artifact(id: id) else {
            throw XCTSkip("unknown model \(id)")
        }
        try XCTSkipUnless(GGUFCatalog.isInstalled(artifact), "\(id) is not downloaded")
        return artifact
    }

    /// The downloader against the real thing: Hugging Face's redirect to its
    /// signed CDN, real `Content-Range` headers, real 8 MiB pieces. The fake
    /// server in `GGUFDownloaderTests` cannot tell us whether our range
    /// parsing matches what that CDN actually sends.
    ///
    /// Destructive: it moves the installed model aside first, and restores it
    /// if the download fails.
    func testItDownloadsFromHuggingFaceForReal() async throws {
        let artifact = try artifact()
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["JOT_GGUF_DOWNLOAD"] == "1",
            "opt-in: set JOT_GGUF_DOWNLOAD=1 (re-downloads the model)"
        )
        let installed = GGUFCatalog.fileURL(artifact)
        let aside = installed.appendingPathExtension("aside")
        try? FileManager.default.removeItem(at: aside)
        if FileManager.default.fileExists(atPath: installed.path) {
            try FileManager.default.moveItem(at: installed, to: aside)
        }
        GGUFReceipt.forget(artifact)
        do {
            let started = Date()
            try await GGUFDownloader.shared.install(artifact) { fraction in
                if Int(fraction * 100) % 25 == 0 { print("  \(Int(fraction * 100))%") }
            }
            print("downloaded \(artifact.id) in \(Int(Date().timeIntervalSince(started)))s")
            try GGUFCatalog.validate(installed, against: artifact)
            try? FileManager.default.removeItem(at: aside)
        } catch {
            if FileManager.default.fileExists(atPath: aside.path) {
                try? FileManager.default.removeItem(at: installed)
                try? FileManager.default.moveItem(at: aside, to: installed)
                GGUFReceipt.write(artifact)
            }
            throw error
        }
    }

    /// The pin, against the bytes actually on disk. If a digest in the
    /// catalog is wrong, this is where it shows — not on a user's machine
    /// after a 900 MB download.
    func testTheInstalledFileMatchesItsPin() throws {
        let artifact = try artifact()
        XCTAssertNoThrow(
            try GGUFCatalog.validate(GGUFCatalog.fileURL(artifact), against: artifact),
            "the installed file does not match its pin"
        )
    }

    func testTheHeaderSaysWhatTheCatalogSays() throws {
        let artifact = try artifact()
        let header = try GGUFHeader.read(at: GGUFCatalog.fileURL(artifact))
        print("\(artifact.id): arch \(header.architecture ?? "?"), \(header.tensorCount) tensors, types \(header.tensorTypes.sorted())")
        XCTAssertEqual(header.architecture, artifact.architecture)
    }

    func testRealSpeechTranscribesOnMetal() async throws {
        let artifact = try artifact()
        guard let clip = ProcessInfo.processInfo.environment["JOT_LIVE_CLIP"] else {
            throw XCTSkip("set JOT_LIVE_CLIP=<caf>")
        }
        let started = Date()
        let text = try await GGUFEngine(artifact: { artifact })
            .transcribe(cafURL: URL(fileURLWithPath: clip), keywords: ["WhisperJot"], deadline: 120)
        print("\(artifact.id) in \(Int(Date().timeIntervalSince(started) * 1000)) ms -> \(text.debugDescription)")
        XCTAssertFalse(text.isEmpty, "a real model on real speech must produce text")
        // Release the model before this process ends. ggml's Metal teardown
        // asserts its residency sets are empty, and a loaded session still
        // holds buffers — so leaving it resident aborts the process at exit
        // (`GGML_ASSERT([rsets->data count] == 0)`). The app does the same on
        // termination; see `GGUFRuntime.unload`.
        await GGUFRuntime.shared.unload()
    }

    /// A clip longer than the model's own window. The families that report
    /// one either refuse a longer clip outright (Qwen3-ASR, Granite) or lose
    /// accuracy past it, so the runtime splits the audio itself — and only a
    /// real model can say whether that loop terminates, covers the whole clip
    /// and joins what comes back. The clip is built from the short one, so
    /// no fixture is needed.
    func testAClipLongerThanTheModelsWindowIsStillTranscribedWhole() async throws {
        let artifact = try artifact()
        guard let clip = ProcessInfo.processInfo.environment["JOT_LIVE_CLIP"] else {
            throw XCTSkip("set JOT_LIVE_CLIP=<caf>")
        }
        let source = try AVAudioFile(forReading: URL(fileURLWithPath: clip))
        let seconds = Double(source.length) / source.processingFormat.sampleRate
        let copies = max(2, Int((45 / seconds).rounded(.up)))
        let long = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("gguf-long-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: long) }
        let destination = try AVAudioFile(
            forWriting: long, settings: source.fileFormat.settings,
            commonFormat: .pcmFormatFloat32, interleaved: false
        )
        for _ in 0..<copies {
            source.framePosition = 0
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: source.processingFormat, frameCapacity: AVAudioFrameCount(source.length)
            ) else { return XCTFail("could not buffer the clip") }
            try source.read(into: buffer)
            try destination.write(from: buffer)
        }

        let started = Date()
        let text = try await GGUFEngine(artifact: { artifact })
            .transcribe(cafURL: long, keywords: [], deadline: 300)
        print("\(artifact.id): \(Int(seconds * Double(copies)))s in \(Int(Date().timeIntervalSince(started) * 1000)) ms -> \(text.debugDescription)")
        XCTAssertFalse(text.isEmpty, "a long clip must still come back with words")
        await GGUFRuntime.shared.unload()
    }
}
