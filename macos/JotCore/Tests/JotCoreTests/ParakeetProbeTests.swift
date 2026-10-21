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

/// Opt-in: loads a downloaded Parakeet model for real and times it. The first
/// load of a model on a Mac includes the one-time Neural Engine compile
/// (seconds to minutes, by model); later loads come from cache (<1 s).
///
///     JOT_PARAKEET_PROBE=1 JOT_VARIANT=ultra swift test --package-path JotCore --filter ParakeetProbeTests
final class ParakeetProbeTests: XCTestCase {
    func testLoadAndWarmUpTheChosenVariant() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["JOT_PARAKEET_PROBE"] == "1" else { throw XCTSkip("opt-in: set JOT_PARAKEET_PROBE=1") }
        let variant = ParakeetVariant(rawValue: env["JOT_VARIANT"] ?? "v3") ?? .v3
        guard ParakeetModel.isInstalled(variant) else { throw XCTSkip("\(variant.rawValue) is not downloaded") }
        let started = Date()
        try await ParakeetRuntime.shared.prewarm(variant)
        print("Parakeet \(variant.rawValue) loaded and warmed in \(Date().timeIntervalSince(started)) s")
        let ready = await ParakeetRuntime.shared.isReady(variant)
        XCTAssertTrue(ready)
    }
}
