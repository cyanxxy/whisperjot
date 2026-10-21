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
import XCTest

/// Language-neutral fixtures in `shared/vectors`, replayed by both this suite
/// and the Windows port's, so the two implementations cannot drift apart
/// silently. This implementation is the oracle: a generated vector is written
/// from what the Swift code does, and checked against it on every run.
///
/// After an intended behaviour change, regenerate with
/// `JOT_WRITE_VECTORS=1 swift test --filter SharedVector` and port the change.
enum SharedVectors {
    static let directory: URL = {
        var url = URL(fileURLWithPath: #filePath)
        while url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
            let candidate = url.appendingPathComponent("shared/vectors", isDirectory: true)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        preconditionFailure("shared/vectors not found above \(#filePath)")
    }()

    static var isWriting: Bool {
        ProcessInfo.processInfo.environment["JOT_WRITE_VECTORS"] == "1"
    }

    static func url(_ name: String) -> URL {
        directory.appendingPathComponent(name)
    }

    static func load<T: Decodable>(_ name: String, as type: T.Type = T.self) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(contentsOf: url(name)))
    }

    /// Writes `generated` (JOT_WRITE_VECTORS=1) or asserts the checked-in file equals it.
    static func check<T: Codable & Equatable>(
        _ name: String, generated: T, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        if isWriting {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            var data = try encoder.encode(generated)
            data.append(0x0A)
            try data.write(to: url(name), options: .atomic)
            return
        }
        let stored: T = try load(name)
        XCTAssertEqual(stored, generated, "\(name) no longer matches the Swift implementation — regenerate it and port the change", file: file, line: line)
    }
}
