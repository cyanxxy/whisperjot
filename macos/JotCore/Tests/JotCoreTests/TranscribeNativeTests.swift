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

/// The native GGUF runtime, when this build has it.
///
/// These are the tests that prove the toolchain rather than our logic: that
/// the xcframework links, that `import CTranscribe` resolves, that ggml's
/// backends come up, and that a Metal device is actually there. Everything
/// downstream — the engine, the catalog — is pointless if this is wrong, and
/// all of it is invisible to a build that compiled fine.
final class TranscribeNativeTests: XCTestCase {

    /// In a build without the framework the whole feature must be absent and
    /// silent, not half-present: this is what a clean clone runs.
    func testAvailabilityMatchesTheBuild() {
        #if JOT_GGUF
        XCTAssertTrue(TranscribeNative.isAvailable)
        #else
        XCTAssertFalse(TranscribeNative.isAvailable)
        XCTAssertNil(TranscribeNative.version)
        XCTAssertTrue(TranscribeNative.start().isEmpty)
        XCTAssertFalse(TranscribeNative.hasMetal)
        #endif
    }

    #if JOT_GGUF

    func testTheLibraryReportsItsVersion() throws {
        let version = try XCTUnwrap(TranscribeNative.version, "the framework is linked but gave no version")
        XCTAssertFalse(version.isEmpty)
        print("transcribe.cpp \(version) (\(TranscribeNative.commit ?? "?"))")
    }

    /// The one that matters: backends start and Metal is among them. A CPU-only
    /// result here would mean the Metal backend did not make it into the
    /// framework, which compiles and links exactly the same.
    func testBackendsStartWithAMetalDevice() {
        let devices = TranscribeNative.start()
        XCTAssertFalse(devices.isEmpty, "no compute devices — backends did not start")
        for device in devices { print("device: \(device.kind) — \(device.name)") }
        XCTAssertTrue(
            TranscribeNative.hasMetal,
            "built with -DGGML_METAL=ON, so a Metal device must be present; got \(devices.map(\.kind))"
        )
    }

    /// Starting is latched, so repeated calls are free and consistent.
    func testStartingTwiceGivesTheSameDevices() {
        XCTAssertEqual(TranscribeNative.start(), TranscribeNative.start())
    }

    #endif
}
