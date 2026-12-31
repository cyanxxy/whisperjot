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

import FluidAudio
import XCTest
@testable import JotCore

@MainActor
final class ParakeetOfflineVerificationTests: RetryFixture {
    // FluidAudio 0.18.5 ModelCache, 2026-12-31. The fake bundles only
    // exercise layout checks. An incomplete vocabulary prevents even
    // the complete-looking ASR fixture from reaching Core ML.
    private func bundles(_ names: Set<String>, at directory: URL) throws {
        for name in names {
            let bundle = directory.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
            try Data([1]).write(to: bundle.appendingPathComponent("coremldata.bin"))
            try Data("program {}".utf8).write(to: bundle.appendingPathComponent("model.mil"))
        }
    }

    private func reject(_ variant: ParakeetVariant, at directory: URL, complete: Bool = false) throws {
        XCTAssertEqual(AsrModels.modelsExist(at: directory, version: variant.version), complete)
        let before = try FileManager.default.subpathsOfDirectory(atPath: directory.path).sorted()
        XCTAssertThrowsError(try ParakeetModel.loadInstalled(variant, from: directory)) { error in
            guard case TranscriptionError.modelUnavailable(let id, let detail) = error else {
                return XCTFail("Missing model must wait for repair: \(error)")
            }
            XCTAssertEqual(id, variant.modelID)
            XCTAssertTrue(detail?.contains("Settings") == true)
            XCTAssertFalse(detail?.contains(directory.path) == true)
            guard case .configWall = RetryDisposition.classify(error, online: true) else {
                return XCTFail("Loading failures must not spend the transport budget")
            }
        }
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: directory.path).sorted(), before)
    }

    func testInstalledCheckDoesNotAuthorizeAnIncompleteOrDamagedCache() throws {
        for variant in ParakeetVariant.allCases {
            let directory = root.appendingPathComponent(ParakeetModel.directory(variant).lastPathComponent)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try reject(variant, at: directory)
            try bundles(ModelNames.ASR.requiredModelsV3(), at: directory)
            let vocab = directory.appendingPathComponent(ModelNames.ASR.vocabularyFile)
            try Data(#"{"0":"only one token"}"#.utf8).write(to: vocab)
            try reject(variant, at: directory, complete: true)
            let encoder = directory.appendingPathComponent(ModelNames.ASR.encoderFile)
            let partial = encoder.appendingPathComponent("weight.bin.partial")
            try Data([1]).write(to: partial)
            try reject(variant, at: directory)
            try FileManager.default.removeItem(at: partial)
            let program = encoder.appendingPathComponent("model.mil")
            try Data(#"program { "@model_path/weights/missing.bin" }"#.utf8).write(to: program)
            try reject(variant, at: directory)
            try FileManager.default.removeItem(at: program)
            try reject(variant, at: directory)
        }
    }

    func testMissingSpotterAndIncompleteProgramNeverReachCoreML() async throws {
        let directory = root.appendingPathComponent("spotter")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            _ = try await ParakeetVocabulary.loadInstalled(from: directory)
            XCTFail("Missing spotter loaded")
        } catch TranscriptionError.localModel {
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        }
        try bundles(ModelNames.CTC.requiredModels, at: directory)
        try Data("{}".utf8).write(to: directory.appendingPathComponent(ModelNames.CTC.vocabularyPath))
        XCTAssertTrue(CtcModels.modelsExist(at: directory))
        let mel = directory.appendingPathComponent(ModelNames.CTC.melSpectrogramPath)
        let program = mel.appendingPathComponent("model.mil")
        try Data(#"program { "@model_path/weights/missing.bin" }"#.utf8).write(to: program)
        XCTAssertFalse(CtcModels.modelsExist(at: directory))
        try FileManager.default.removeItem(at: program)
        XCTAssertFalse(CtcModels.modelsExist(at: directory))
    }

    private actor BrokenModel: TranscriptionEngine {
        let modelID = ParakeetVariant.v3.modelID
        private let directory: URL
        private(set) var calls = 0

        init(_ directory: URL) { self.directory = directory }
        func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
            calls += 1
            _ = try ParakeetModel.loadInstalled(.v3, from: directory)
            return "unexpected"
        }
    }

    func testMissingModelKeepsRecordingAndTokenizerFailureUsesPlainDecoder() async throws {
        let directory = root.appendingPathComponent(ParakeetModel.directory(.v3).lastPathComponent)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let engine = BrokenModel(directory)
        let microphone = ScriptedMicrophones([.speaking(Speech.samples(seconds: 1))])
        let insertion = DictationCoordinatorTests.FakeInserter()
        let c = DictationCoordinator(
            audioFactory: { AudioCaptureEngine(makeGraph: { microphone.next() }) },
            transcription: EngineTranscriptionService(engine: engine), insertion: insertion,
            noiseHandlingEnabled: { false }, currentProvider: { .parakeet }, secureInputActive: { false }
        )
        let history = try XCTUnwrap(store)
        c.onSessionUpdate = { history.upsert(meta: $0, folder: $1) }
        XCTAssertTrue(c.handle(.begin))
        let folder = try XCTUnwrap(c.activeSessionFolder)
        let deadline = ContinuousClock.now + .seconds(5)
        while !microphone.finished, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(microphone.finished)
        c.handle(.finalize)
        while !c.state.isTerminal, ContinuousClock.now < deadline { await Task.yield() }
        let attempts = await engine.calls
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(c.state, .failed(.modelAccess))
        XCTAssertNil(insertion.insertedText)
        await c.prepareForTermination()
        let reopened = try HistoryStore(databaseURL: root.appendingPathComponent("history.sqlite"))
        reopened.reindex()
        XCTAssertEqual(reopened.records().map(\.errorCode), ["model"])
        XCTAssertEqual(meta(folder).provider, "parakeet")
        XCTAssertTrue(FileLayout.hasAudio(in: folder))
        let audio = FileLayout.audioCAF(in: folder)
        let original = try Data(contentsOf: audio)
        for missing in [true, false] {
            if !missing { try Data("{".utf8).write(to: directory.appendingPathComponent("tokenizer.json")) }
            var attempts: [String] = []
            let text = try await ParakeetRuntime.decode(audio) { _ in
                attempts.append("boost")
                _ = try await CtcTokenizer.load(from: directory)
                return "unexpected"
            } plain: {
                attempts.append("plain")
                return "words"
            }
            XCTAssertEqual(text, "words")
            XCTAssertEqual(attempts, ["boost", "plain"])
            XCTAssertEqual(try Data(contentsOf: audio), original)
        }
    }
}
