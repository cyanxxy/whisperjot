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

import XCTest
@testable import JotCore

/// The receipt notices a model directory that changed after it last worked —
/// a truncated download, a half-written bundle, a damaged file — all of which
/// pass a file-names-only presence check.
final class LocalModelReceiptTests: XCTestCase {

    private var root: URL!
    private var model: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("receipt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Receipts are written under Jot's Application Support; point that at
        // the temporary tree so the test never touches the real one.
        FileLayout.overrideRoot = root
        model = root.appendingPathComponent("model", isDirectory: true)
        try FileManager.default.createDirectory(
            at: model.appendingPathComponent("encoder.mlmodelc", isDirectory: true),
            withIntermediateDirectories: true
        )
        try write("encoder.mlmodelc/weights.bin", "the weights")
        try write("encoder.mlmodelc/model.mil", "the graph")
        try write("vocab.json", "{}")
    }

    override func tearDownWithError() throws {
        FileLayout.overrideRoot = nil
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ relative: String, _ contents: String) throws {
        let url = model.appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data(contents.utf8).write(to: url)
    }

    private func verify() -> LocalModelReceipt.Verdict {
        LocalModelReceipt.verify(variant: "test", modelDirectory: model)
    }

    // MARK: - The happy path

    func testNothingRecordedYetIsNotAFailure() {
        XCTAssertEqual(verify(), .unrecorded, "an upgrade has no receipt and must still dictate")
    }

    func testAnUnchangedTreeVerifies() {
        XCTAssertTrue(LocalModelReceipt.record(variant: "test", modelDirectory: model))
        XCTAssertEqual(verify(), .ok)
    }

    func testVerifyingTwiceIsStable() {
        LocalModelReceipt.record(variant: "test", modelDirectory: model)
        XCTAssertEqual(verify(), .ok)
        XCTAssertEqual(verify(), .ok)
    }

    // MARK: - What it must catch

    func testAChangedFileIsCaught() throws {
        LocalModelReceipt.record(variant: "test", modelDirectory: model)
        try write("encoder.mlmodelc/weights.bin", "the weights, damaged")
        XCTAssertEqual(verify(), .changed(["encoder.mlmodelc/weights.bin"]))
    }

    /// Same length, different bytes — the case a size check misses.
    func testSameSizeDifferentBytesIsCaught() throws {
        LocalModelReceipt.record(variant: "test", modelDirectory: model)
        try write("encoder.mlmodelc/weights.bin", "the weightS")
        XCTAssertEqual(verify(), .changed(["encoder.mlmodelc/weights.bin"]))
    }

    func testAMissingFileIsCaught() throws {
        LocalModelReceipt.record(variant: "test", modelDirectory: model)
        try FileManager.default.removeItem(at: model.appendingPathComponent("vocab.json"))
        XCTAssertEqual(verify(), .changed(["vocab.json"]))
    }

    /// Something wrote into the model directory: also a change, because the
    /// tree is no longer the one that worked.
    func testAnExtraFileIsCaught() throws {
        LocalModelReceipt.record(variant: "test", modelDirectory: model)
        try write("encoder.mlmodelc/stray.bin", "who put this here")
        XCTAssertEqual(verify(), .changed(["encoder.mlmodelc/stray.bin"]))
    }

    func testAnAbsentModelDirectoryIsAbsentNotChanged() throws {
        LocalModelReceipt.record(variant: "test", modelDirectory: model)
        try FileManager.default.removeItem(at: model)
        XCTAssertEqual(verify(), .absent)
    }

    // MARK: - Forgetting

    func testForgettingReturnsToUnrecorded() {
        LocalModelReceipt.record(variant: "test", modelDirectory: model)
        XCTAssertEqual(verify(), .ok)
        LocalModelReceipt.forget(variant: "test")
        XCTAssertEqual(verify(), .unrecorded)
    }

    // MARK: - Where it writes

    /// It must never write into the model's own directory: that folder
    /// belongs to FluidAudio's cache, and we neither add to nor change
    /// anything in a folder we do not own.
    func testTheReceiptIsNotWrittenInsideTheModelDirectory() throws {
        let before = LocalModelReceipt.scan(model)
        LocalModelReceipt.record(variant: "test", modelDirectory: model)
        XCTAssertEqual(LocalModelReceipt.scan(model), before)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: LocalModelReceipt.receiptURL(variant: "test").path
            )
        )
    }

    // MARK: - Large files

    /// Above the full-hash limit only the ends and the length are hashed, so
    /// a truncation must still be caught — that is the failure this is for.
    func testATruncatedLargeFileIsCaught() throws {
        let big = model.appendingPathComponent("big.bin")
        let size = LocalModelReceipt.fullHashLimit + LocalModelReceipt.sampleSize
        try Data(repeating: 0xAB, count: size).write(to: big)
        LocalModelReceipt.record(variant: "test", modelDirectory: model)
        XCTAssertEqual(verify(), .ok)
        try Data(repeating: 0xAB, count: size - 4096).write(to: big)
        XCTAssertEqual(verify(), .changed(["big.bin"]))
    }
}
