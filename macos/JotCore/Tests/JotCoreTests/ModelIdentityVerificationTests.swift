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

import Synchronization
import XCTest
@testable import JotCore

private final class SwitchingEngine: TranscriptionEngine {
    typealias Model = GGUFCatalog.Artifact
    let selection: Mutex<Model?>
    let after: Model?
    let partial: Bool
    let answersTheSameTwice = true

    init(before: Model, after: Model?, partial: Bool) {
        selection = Mutex(before)
        self.after = after
        self.partial = partial
    }

    // Read the same dynamic property the service reads in production.
    var modelID: String { GGUFEngine(artifact: { self.selection.withLock { $0 } }).modelID }

    func transcript(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> EngineTranscript {
        // GGUFEngine.transcript takes one artifact before the native run.
        // The text labels its producer independently of the result metadata.
        let producer = selection.withLock { $0?.id }
        await Task.yield()
        selection.withLock { $0 = after }
        return EngineTranscript(text: producer ?? "missing", isPartial: partial)
    }

    func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        try await transcript(cafURL: cafURL, keywords: keywords, deadline: deadline).text
    }
}

@MainActor
final class ModelIdentityVerificationTests: RetryFixture {
    func testStoredModelIdentifiesTheRunEvenWhenSelectionChanges() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["JOT_VERIFY"] != "1", "Run scripts/verify.sh for model ownership")
        let models = Array(GGUFCatalog.all.prefix(2))
        XCTAssertEqual(models.count, 2)
        var lost = [String]()
        for before in models {
            for after: GGUFCatalog.Artifact? in [models[0], models[1], nil] {
                for partial in [true, false] {
                    let engine = SwitchingEngine(before: before, after: after, partial: partial)
                    let folder = try makeRow(.failed)
                    let queue = RetryQueue(store: store, transcription: EngineTranscriptionService(engine: engine),
                                           isOnline: { false }, audioRetentionDays: { 0 }, currentProvider: { .gguf })
                    let outcome = await queue.retrySingle(record(folder))
                    XCTAssertEqual(outcome, partial ? .recoveredPartly : .recovered)
                    store.reindex()
                    let saved = meta(folder)
                    let indexed = try XCTUnwrap(store.records().first)
                    XCTAssertEqual(saved.provider, "gguf")
                    XCTAssertEqual(saved.rawTranscript, before.id)
                    XCTAssertEqual(indexed.rawTranscript, before.id)
                    XCTAssertEqual(saved.isPartial, partial)
                    if saved.modelID != before.id {
                        lost.append("decoder=\(before.id), stored=\(saved.modelID ?? "missing"), partial=\(partial)")
                    }
                    XCTAssertTrue(store.delete(id: indexed.id, removeFolder: true))
                }
            }
        }
        XCTAssertTrue(lost.isEmpty, "\(lost.count) of 12 model mismatches. \(lost.prefix(4))")
    }
}
