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

/// The header reader, against files built byte by byte here — including the
/// hostile ones. A model file is untrusted input: it is chosen by the user but
/// written by someone else, and a count inside it must never become an
/// allocation.
final class GGUFHeaderTests: XCTestCase {

    private var url: URL!

    override func setUpWithError() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("gguf-\(UUID().uuidString).gguf")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Building a file

    private struct Builder {
        var data = Data()

        mutating func magic(_ text: String = "GGUF") { data.append(contentsOf: Array(text.utf8)) }
        mutating func u32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        mutating func u64(_ value: UInt64) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }

        mutating func string(_ value: String) {
            let bytes = Array(value.utf8)
            u64(UInt64(bytes.count))
            data.append(contentsOf: bytes)
        }

        /// A string-valued metadata entry.
        mutating func entry(_ key: String, _ value: String) {
            string(key)
            u32(8)
            string(value)
        }

        /// A string-array metadata entry.
        mutating func entry(_ key: String, _ values: [String]) {
            string(key)
            u32(9)
            u32(8)
            u64(UInt64(values.count))
            for value in values { string(value) }
        }

        /// A u32-valued entry, for exercising the skip paths.
        mutating func entry(_ key: String, _ value: UInt32) {
            string(key)
            u32(4)
            u32(value)
        }

        mutating func tensor(name: String, dims: [UInt64], type: UInt32) {
            string(name)
            u32(UInt32(dims.count))
            for dim in dims { u64(dim) }
            u32(type)
            u64(0)
        }
    }

    private func write(_ builder: Builder) throws {
        try builder.data.write(to: url)
    }

    /// A small, valid Parakeet-shaped file.
    private func validFile(architecture: String = "parakeet") throws {
        var builder = Builder()
        builder.magic()
        builder.u32(3)
        builder.u64(2) // tensors
        builder.u64(4) // kv
        builder.entry("general.architecture", architecture)
        builder.entry("general.name", "Parakeet TDT 0.6B v3")
        builder.entry("general.languages", ["en", "nl", "de"])
        builder.entry("some.count", UInt32(7))
        builder.tensor(name: "encoder.weight", dims: [1024, 512], type: 8)
        builder.tensor(name: "decoder.bias", dims: [512], type: 0)
        try write(builder)
    }

    // MARK: - The happy path

    func testReadsWhatTheFileClaims() throws {
        try validFile()
        let header = try GGUFHeader.read(at: url)
        XCTAssertEqual(header.version, 3)
        XCTAssertEqual(header.tensorCount, 2)
        XCTAssertEqual(header.architecture, "parakeet")
        XCTAssertEqual(header.name, "Parakeet TDT 0.6B v3")
        XCTAssertEqual(header.languages, ["en", "nl", "de"])
        XCTAssertEqual(header.tensorTypes, ["Q8_0", "F32"])
    }

    func testVersionTwoIsAlsoRead() throws {
        var builder = Builder()
        builder.magic()
        builder.u32(2)
        builder.u64(0)
        builder.u64(1)
        builder.entry("general.architecture", "whisper")
        try write(builder)
        XCTAssertEqual(try GGUFHeader.read(at: url).architecture, "whisper")
    }

    /// Unknown metadata entries must be stepped over, not choke the reader:
    /// publishers add keys we have never heard of.
    func testUnknownEntriesAreSkipped() throws {
        var builder = Builder()
        builder.magic()
        builder.u32(3)
        builder.u64(0)
        builder.u64(3)
        builder.entry("vocab.size", UInt32(51_866))
        builder.entry("general.architecture", "qwen3_asr")
        builder.entry("tokenizer.tokens", ["a", "b", "c"])
        try write(builder)
        XCTAssertEqual(try GGUFHeader.read(at: url).architecture, "qwen3_asr")
    }

    /// An empty metadata string, and an empty array, are legitimate and must
    /// not read as the end of the file.
    ///
    /// This is not hypothetical: Whisper's token list holds exactly one empty
    /// token (index 50256), and because `FileHandle.read(upToCount: 0)`
    /// answers nil on Darwin, every Whisper GGUF in the catalog read as
    /// `.truncated`. `GGUFCatalog.validate` then refused both Whisper models
    /// after their 886 MB download, with no way for the user to get past it.
    func testEmptyStringsAndArraysAreNotAnEndOfFile() throws {
        var builder = Builder()
        builder.magic()
        builder.u32(3)
        builder.u64(1) // tensors
        builder.u64(4) // kv
        builder.entry("general.architecture", "whisper")
        // A token list with an empty token in it, as Whisper's has.
        builder.entry("tokenizer.ggml.tokens", ["hello", "", "world"])
        builder.entry("general.name", "")
        builder.entry("empty.list", [String]())
        builder.tensor(name: "encoder.weight", dims: [8], type: 8)
        try write(builder)

        let header = try GGUFHeader.read(at: url)
        XCTAssertEqual(header.architecture, "whisper")
        XCTAssertEqual(header.name, "")
        XCTAssertEqual(header.tensorCount, 1)
    }

    func testALanguageListWrittenAsOneStringStillReads() throws {
        var builder = Builder()
        builder.magic()
        builder.u32(3)
        builder.u64(0)
        builder.u64(1)
        builder.entry("general.languages", "en, nl ,de")
        try write(builder)
        XCTAssertEqual(try GGUFHeader.read(at: url).languages, ["en", "nl", "de"])
    }

    // MARK: - Refusals

    func testNotAGGUFFile() throws {
        var builder = Builder()
        builder.magic("JUNK")
        builder.u32(3)
        try write(builder)
        XCTAssertThrowsError(try GGUFHeader.read(at: url)) { error in
            XCTAssertEqual(error as? GGUFHeader.Failure, .notGGUF)
        }
    }

    func testAnEmptyFileIsTruncatedNotGGUF() throws {
        try Data().write(to: url)
        XCTAssertThrowsError(try GGUFHeader.read(at: url)) { error in
            XCTAssertEqual(error as? GGUFHeader.Failure, .truncated)
        }
    }

    func testAMissingFileIsUnreadable() {
        XCTAssertThrowsError(
            try GGUFHeader.read(at: url.appendingPathExtension("nope"))
        ) { error in
            XCTAssertEqual(error as? GGUFHeader.Failure, .unreadable)
        }
    }

    func testVersionOneIsRefused() throws {
        var builder = Builder()
        builder.magic()
        builder.u32(1)
        try write(builder)
        XCTAssertThrowsError(try GGUFHeader.read(at: url)) { error in
            XCTAssertEqual(error as? GGUFHeader.Failure, .unsupportedVersion(1))
        }
    }

    func testAFutureVersionIsRefused() throws {
        var builder = Builder()
        builder.magic()
        builder.u32(99)
        try write(builder)
        XCTAssertThrowsError(try GGUFHeader.read(at: url)) { error in
            XCTAssertEqual(error as? GGUFHeader.Failure, .unsupportedVersion(99))
        }
    }

    func testHeaderCutShortIsTruncated() throws {
        var builder = Builder()
        builder.magic()
        builder.u32(3)
        builder.u64(0)
        builder.u64(2) // claims two entries
        builder.entry("general.architecture", "parakeet")
        // and stops.
        try write(builder)
        XCTAssertThrowsError(try GGUFHeader.read(at: url)) { error in
            XCTAssertEqual(error as? GGUFHeader.Failure, .truncated)
        }
    }

    // MARK: - Hostile counts

    /// The whole point: a 4-billion count must be refused by arithmetic
    /// before anything is allocated, and in constant time.
    func testAnAbsurdTensorCountIsRefusedImmediately() throws {
        var builder = Builder()
        builder.magic()
        builder.u32(3)
        builder.u64(UInt64(UInt32.max))
        builder.u64(0)
        try write(builder)
        let started = Date()
        XCTAssertThrowsError(try GGUFHeader.read(at: url)) { error in
            guard case .implausible = error as? GGUFHeader.Failure else {
                return XCTFail("expected .implausible, got \(error)")
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1, "it must refuse without trying")
    }

    func testAnAbsurdMetadataCountIsRefused() throws {
        var builder = Builder()
        builder.magic()
        builder.u32(3)
        builder.u64(0)
        builder.u64(1 << 40)
        try write(builder)
        XCTAssertThrowsError(try GGUFHeader.read(at: url))
    }

    func testAnAbsurdStringLengthIsRefused() throws {
        var builder = Builder()
        builder.magic()
        builder.u32(3)
        builder.u64(0)
        builder.u64(1)
        builder.u64(UInt64(1) << 40) // a key that claims a terabyte
        try write(builder)
        XCTAssertThrowsError(try GGUFHeader.read(at: url)) { error in
            guard case .implausible = error as? GGUFHeader.Failure else {
                return XCTFail("expected .implausible, got \(error)")
            }
        }
    }

    func testAnAbsurdArrayCountIsRefused() throws {
        var builder = Builder()
        builder.magic()
        builder.u32(3)
        builder.u64(0)
        builder.u64(1)
        builder.string("general.languages")
        builder.u32(9)
        builder.u32(8)
        builder.u64(UInt64(1) << 40)
        try write(builder)
        XCTAssertThrowsError(try GGUFHeader.read(at: url))
    }

    func testTooManyTensorDimensionsIsRefused() throws {
        var builder = Builder()
        builder.magic()
        builder.u32(3)
        builder.u64(1)
        builder.u64(0)
        builder.string("weird.tensor")
        builder.u32(64) // no tensor has 64 dimensions
        try write(builder)
        XCTAssertThrowsError(try GGUFHeader.read(at: url)) { error in
            guard case .implausible = error as? GGUFHeader.Failure else {
                return XCTFail("expected .implausible, got \(error)")
            }
        }
    }

    func testAnUnknownMetadataTypeIsRefused() throws {
        var builder = Builder()
        builder.magic()
        builder.u32(3)
        builder.u64(0)
        builder.u64(1)
        builder.string("mystery")
        builder.u32(77)
        try write(builder)
        XCTAssertThrowsError(try GGUFHeader.read(at: url)) { error in
            guard case .implausible = error as? GGUFHeader.Failure else {
                return XCTFail("expected .implausible, got \(error)")
            }
        }
    }

    // MARK: - Type naming

}
