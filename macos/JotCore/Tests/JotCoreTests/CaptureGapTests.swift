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

import AVFAudio
import XCTest
@testable import JotCore

@MainActor final class CaptureGapTests: XCTestCase {
    func testConversionGap() async throws {
        try await capture([1, 3, 4], frames: 4800, gaps: [])
        try await capture([1, 2, 3], frames: 3200, gaps: [0.1])
    }

    private func capture(_ values: [Int], frames: Int64, gaps: [Double]) async throws {
        let samples = values.flatMap { Array(repeating: Int16($0), count: 1600) }
        let mics = ScriptedMicrophones([.speaking(samples)])
        let engine = AudioCaptureEngine(makeGraph: { mics.next() }) { converter, input, output in
            if input.int16ChannelData?[0][0] == 2 { throw CocoaError(.fileReadCorruptFile) }
            try AudioCaptureEngine.convertBuffer(converter, input, output)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        try engine.start(writingTo: url, pcmSink: nil)
        let limit = ContinuousClock.now + .seconds(2)
        while !mics.finished && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        let result = await engine.stop()
        XCTAssertTrue(mics.finished)
        XCTAssertEqual(result.framesWritten, frames)
        XCTAssertEqual(result.gapMarkers, gaps)
    }
}
