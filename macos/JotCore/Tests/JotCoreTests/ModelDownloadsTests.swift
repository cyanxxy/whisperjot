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

/// The tracker exists for the cases a pane's own state got wrong: a second
/// click while a download runs, and progress that outlives the download.
@MainActor
final class ModelDownloadsTests: XCTestCase {

    private actor Probe {
        private(set) var starts = 0
        private(set) var report: (@Sendable (Double) -> Void)?

        func started(_ report: @escaping @Sendable (Double) -> Void) {
            starts += 1
            self.report = report
        }
    }

    private struct Refused: Error {}

    /// Lets the main actor run the hops a progress report takes to land.
    private func settle(until done: () -> Bool) async {
        for _ in 0..<1_000 where !done() { await Task.yield() }
    }

    func testASecondStartWhileOneRunsDownloadsOnce() async {
        let downloads = ModelDownloads()
        let probe = Probe()
        let (gate, open) = AsyncStream<Void>.makeStream()

        let first = downloads.start(.parakeet) { report in
            await probe.started(report)
            for await _ in gate { break }
        }
        let second = downloads.start(.parakeet) { report in await probe.started(report) }

        XCTAssertNil(second)
        XCTAssertTrue(downloads.isRunning(.parakeet))
        XCTAssertFalse(downloads.isRunning(.gguf), "one download must not block another kind")

        open.yield()
        await first?.value
        let starts = await probe.starts
        XCTAssertEqual(starts, 1)
        XCTAssertFalse(downloads.isRunning(.parakeet))
    }

    func testProgressShowsWhileRunningAndALateReportDoesNotBringItBack() async {
        let downloads = ModelDownloads()
        let probe = Probe()
        let (gate, open) = AsyncStream<Void>.makeStream()

        let task = downloads.start(.gguf) { report in
            await probe.started(report)
            report(0.4)
            for await _ in gate { break }
        }
        await settle { downloads.progress(.gguf) != nil }
        XCTAssertEqual(downloads.progress(.gguf), 0.4)

        open.yield()
        await task?.value
        XCTAssertNil(downloads.progress(.gguf))

        // The downloader's own queue can still be holding a report.
        await probe.report?(0.9)
        for _ in 0..<50 { await Task.yield() }
        XCTAssertNil(downloads.progress(.gguf))
        XCTAssertFalse(downloads.isRunning(.gguf))
    }

    func testAFailureIsKeptUntilTheNextAttempt() async {
        let downloads = ModelDownloads()

        await downloads.start(.speechDetector) { _ in throw Refused() }?.value
        XCTAssertTrue(downloads.failure(.speechDetector) is Refused)
        XCTAssertFalse(downloads.isRunning(.speechDetector), "a failed download must be startable again")

        await downloads.start(.speechDetector) { _ in }?.value
        XCTAssertNil(downloads.failure(.speechDetector))
    }
}
