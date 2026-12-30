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

import XCTest
@testable import JotCore

/// Use the production selection and request binding, scripting only inference.
private struct SwitchingEngine: TranscriptionEngine {
    let base: any TranscriptionEngine
    let changeSelection: @Sendable () -> Void
    let partial: Bool
    let answersTheSameTwice = true

    func forRequest() -> Self {
        Self(base: base.forRequest(), changeSelection: changeSelection, partial: partial)
    }

    var modelID: String { base.modelID }

    func transcript(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> EngineTranscript {
        let producer = base.modelID
        changeSelection()
        // A second attempt on this same request must also use the original model.
        XCTAssertEqual(base.modelID, producer)
        return EngineTranscript(text: producer, isPartial: partial)
    }

    func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        try await transcript(cafURL: cafURL, keywords: keywords, deadline: deadline).text
    }
}

@MainActor
final class ModelIdentityVerificationTests: RetryFixture {
    func testStoredModelIdentifiesTheRunEvenWhenSelectionChanges() async throws {
        let settings = SettingsStore()
        let previous = UserDefaults.standard.object(forKey: "ggufModel")
        defer { UserDefaults.standard.set(previous, forKey: "ggufModel") }
        let models = Array(GGUFCatalog.all.prefix(2))
        XCTAssertEqual(models.count, 2)
        let engine = GGUFEngine()
        for before in models {
            for after in models.map({ Optional($0.id) }) + [nil] {
                for partial in [true, false] {
                    settings.setGGUFModel(before.id)
                    try await checkRetry(.gguf, engine, producer: before.id, partial: partial) {
                        settings.setGGUFModel(after)
                    }
                    XCTAssertEqual(engine.forRequest().modelID, after ?? "gguf")
                }
            }
        }
    }

    func testParakeetSwitchAppliesToNextRequest() async throws {
        let settings = SettingsStore()
        let previous = UserDefaults.standard.object(forKey: "parakeetVariant")
        defer { UserDefaults.standard.set(previous, forKey: "parakeetVariant") }
        let engine = ParakeetEngine()
        for before in ParakeetVariant.allCases {
            for after in ParakeetVariant.allCases {
                settings.setParakeetVariant(before)
                try await checkRetry(.parakeet, engine, producer: before.modelID, partial: false) {
                    settings.setParakeetVariant(after)
                }
                XCTAssertEqual(engine.forRequest().modelID, after.modelID)
            }
        }
    }

    private func checkRetry(
        _ provider: SettingsStore.TranscriptionProvider, _ base: any TranscriptionEngine,
        producer: String, partial: Bool, changeSelection: @escaping @Sendable () -> Void
    ) async throws {
        let engine = SwitchingEngine(base: base, changeSelection: changeSelection, partial: partial)
        let folder = try makeRow(.failed)
        let queue = RetryQueue(store: store, transcription: EngineTranscriptionService(engine: engine),
                               isOnline: { false }, audioRetentionDays: { 0 }, currentProvider: { provider })
        let outcome = await queue.retrySingle(record(folder))
        XCTAssertEqual(outcome, partial ? .recoveredPartly : .recovered)
        store.reindex()
        let saved = meta(folder)
        let indexed = try XCTUnwrap(store.records().first)
        XCTAssertEqual(saved.provider, provider.rawValue)
        XCTAssertEqual(saved.rawTranscript, producer)
        XCTAssertEqual(indexed.rawTranscript, producer)
        XCTAssertEqual(saved.isPartial, partial)
        XCTAssertEqual(indexed.isPartial, partial)
        XCTAssertEqual(saved.modelID, producer)
        XCTAssertTrue(store.delete(id: indexed.id, removeFolder: true))
    }
}
