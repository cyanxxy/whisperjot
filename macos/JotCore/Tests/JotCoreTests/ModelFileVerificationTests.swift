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

@MainActor
final class ModelFileVerificationTests: RetryFixture {
    private struct Header: Decodable {
        let version: UInt32
        let family: String
        let name: String?
        let languages: [String]
        let file: String
        let metadata: Int
        let descriptor: Int
    }

    private func fixtures() throws -> (URL, [Header]) {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["JOT_MODEL_CASES"])
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        let rows = try Data(contentsOf: folder.appendingPathComponent("rows.json"))
        return (folder, try JSONDecoder().decode([Header].self, from: rows))
    }

    // ggml/include/gguf.h in transcribe.cpp af4ea6d, reviewed 2026-12-26.
    // These are synthetic data files. No native model is loaded.
    func testHeadersAndCatalogAdmission() throws {
        let (folder, cases) = try fixtures()
        XCTAssertEqual(cases.count, 42)
        for item in cases {
            let url = folder.appendingPathComponent(item.file)
            let header = try GGUFHeader.read(at: url)
            XCTAssertEqual(header.version, item.version)
            XCTAssertEqual(header.tensorCount, 1)
            XCTAssertEqual(header.tensorTypes, ["F32"])
            XCTAssertEqual(header.architecture, item.family)
            XCTAssertEqual(header.name, item.name)
            XCTAssertEqual(header.languages, item.languages)
            var entry = try XCTUnwrap(GGUFCatalog.all.first)
            entry.filename = item.file
            entry.architecture = item.family
            entry.bytes = Int64(try Data(contentsOf: url).count)
            entry.sha256 = try LocalModelReceipt.sha256(of: url)
            try GGUFCatalog.validate(url, against: entry)
            entry.architecture = "other"
            XCTAssertThrowsError(try GGUFCatalog.validate(url, against: entry)) { error in
                XCTAssertEqual(error as? GGUFCatalog.InstallFailure, .wrongArchitecture(expected: "other", got: item.family))
            }
        }
    }

    func testEachInterruptedTensorDescriptorIsRefused() throws {
        let (folder, cases) = try fixtures()
        let cut = root.appendingPathComponent("part.gguf")
        var count = 0
        for item in cases where item.file.hasPrefix("whisper-") && item.name == nil {
            let data = try Data(contentsOf: folder.appendingPathComponent(item.file))
            for end in item.metadata..<item.descriptor {
                try data.prefix(end).write(to: cut)
                XCTAssertThrowsError(try GGUFHeader.read(at: cut)) { error in
                    XCTAssertEqual(error as? GGUFHeader.Failure, .truncated)
                }
                count += 1
            }
        }
        XCTAssertEqual(count, 92)
    }

    func testStoredChoiceAndInstalledFilesAreIndependent() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JOT_VERIFY"] == "1")
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "ggufModel")
        defer { defaults.set(previous, forKey: "ggufModel") }
        let settings = SettingsStore()
        let all = GGUFCatalog.all
        XCTAssertEqual(all.count, 7)
        XCTAssertEqual(Set(all.map(\.id)).count, all.count)
        XCTAssertEqual(Set(all.map { GGUFCatalog.fileURL($0) }).count, all.count)
        for first in all {
            for next in all.map({ Optional($0.id) }) + [nil, "unlisted"] {
                settings.setGGUFModel(first.id)
                XCTAssertEqual(settings.ggufModel, first)
                settings.setGGUFModel(next)
                XCTAssertEqual(settings.ggufModel, all.first { $0.id == next })
            }
        }
        try FileManager.default.createDirectory(at: GGUFCatalog.directory, withIntermediateDirectories: true)
        for var model in all {
            model.bytes = 128
            let part = GGUFCatalog.partialURL(model)
            let final = GGUFCatalog.fileURL(model)
            try Data(repeating: 1, count: 128).write(to: part)
            XCTAssertFalse(GGUFCatalog.isInstalled(model))
            for length in [127, 128, 129] {
                try Data(repeating: 2, count: length).write(to: final)
                XCTAssertEqual(GGUFCatalog.isInstalled(model), length == 128)
            }
        }
    }
}
