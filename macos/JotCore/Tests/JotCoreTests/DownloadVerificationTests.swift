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

private actor ScriptedPieces {
    let payload: Data
    let actions: [Character]
    let origin: URL
    let cdn: URL
    private(set) var requests = ""

    init(_ payload: Data, script: String, origin: URL, cdn: URL) {
        self.payload = payload
        actions = Array(script)
        self.origin = origin
        self.cdn = cdn
    }

    // RFC 9110 sections 14 and 15, reviewed 2026-12-26. No URLSession.
    func fetch(_ url: URL, _ from: Int64, _ through: Int64) throws -> GGUFDownloader.Response {
        let i = requests.count / 2
        XCTAssertTrue(url == cdn || url == origin)
        requests += (url == cdn ? "C" : "O") + String(from / 1024)
        XCTAssertEqual(from % 1024, 0)
        XCTAssertEqual(through, Int64(payload.count - 1))
        guard i < actions.count else { throw CancellationError() }
        var status = 206
        var offset: Int64? = from
        let data: Data
        switch actions[i] {
        case "P": data = Data(payload[Int(from)..<(Int(from) + 1024)])
        case "A": offset = 0; data = payload.prefix(1024)
        case "R": data = Data(payload.dropFirst(Int(from)))
        case "F": status = 200; offset = nil; data = payload
        case "W": offset = from + 1; data = Data([1])
        case "M": offset = nil; data = Data([1])
        case "Z": data = Data()
        case "O": data = payload + Data([1])
        case "N": status = 503; offset = nil; data = Data()
        case "S": status = 200; offset = nil; data = payload.prefix(1024)
        case "E": status = 200; offset = nil; data = Data()
        case "C": throw CancellationError()
        default: throw GGUFDownloader.Failure.install("bad script")
        }
        return .init(status: status, body: data, finalURL: cdn, rangeStart: offset)
    }
}

@MainActor
final class DownloadVerificationTests: RetryFixture {
    private let payload = Data((0..<4096).map { UInt8($0 % 251) })

    private func artifact() throws -> GGUFCatalog.Artifact {
        let reference = root.appendingPathComponent("reference")
        try payload.write(to: reference)
        try FileManager.default.createDirectory(at: GGUFCatalog.directory, withIntermediateDirectories: true)
        return GGUFCatalog.Artifact(id: "fixture", displayName: "Fixture", summary: "", repository: "fixture/test",
                                   revision: "fixture", filename: "sample.bin", bytes: Int64(payload.count),
                                   sha256: try LocalModelReceipt.sha256(of: reference), architecture: "test",
                                   languages: [], licence: "MIT")
    }

    private func run(_ model: GGUFCatalog.Artifact, _ script: String) async throws -> (String, String, Bool) {
        let server = ScriptedPieces(payload, script: script, origin: try XCTUnwrap(model.downloadURL),
                                    cdn: try XCTUnwrap(URL(string: "https://cdn.invalid/piece")))
        let progress = Mutex<[Double]>([])
        let downloader = GGUFDownloader(fetch: { try await server.fetch($0, $1, $2) }, retryPause: .zero)
        var success = false
        do {
            try await downloader.install(model) { value in progress.withLock { $0.append(value) } }
            success = true
        } catch let error as GGUFDownloader.Failure {
            if case .install = error { throw error }
        }
        let values = progress.withLock { $0 }
        XCTAssertTrue(values.allSatisfy { (0...1).contains($0) && ($0 * 4).rounded() == $0 * 4 })
        return (await server.requests, values.map { String(Int($0 * 4)) }.joined(), success)
    }

    func testEveryThreeReplyPrefix() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipIf(env["JOT_VERIFY"] != "1", "Run scripts/verify.sh for the transfer traces")
        let path = try XCTUnwrap(env["JOT_DOWNLOAD_CASES"])
        let rows = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(rows.count, 864)
        let model = try artifact()
        let part = GGUFCatalog.partialURL(model)
        let installed = GGUFCatalog.fileURL(model)
        let old = Data([9, 8, 7])
        for row in rows {
            let f = row.split(separator: " ")
            let count = try XCTUnwrap(Int(f[4]))
            try old.write(to: installed)
            GGUFReceipt.forget(model)
            try payload.prefix(try XCTUnwrap(Int(f[0])) * 1024).write(to: part)
            let (requests, progress, success) = try await run(model, String(f[1]))
            guard requests == f[2], progress == f[3], success == (count == 4) else {
                return XCTFail("\(row): requests=\(requests), progress=\(progress), success=\(success)")
            }
            XCTAssertEqual(try Data(contentsOf: installed), success ? payload : old, String(row))
            XCTAssertEqual(GGUFReceipt.matches(model), success, String(row))
            if success {
                XCTAssertFalse(FileManager.default.fileExists(atPath: part.path))
            } else {
                XCTAssertEqual(try Data(contentsOf: part), payload.prefix(count * 1024), String(row))
            }
        }
    }

    func testCancellationThenResumeAtEveryBoundary() async throws {
        let model = try artifact()
        for prefix in 0...3 {
            let part = GGUFCatalog.partialURL(model)
            let target = GGUFCatalog.fileURL(model)
            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
            GGUFReceipt.forget(model)
            try Data().write(to: part)
            let (_, _, ok) = try await run(model, String(repeating: "P", count: prefix) + "C")
            XCTAssertFalse(ok)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
            XCTAssertEqual(try Data(contentsOf: part), payload.prefix(prefix * 1024))
            let (calls, _, completed) = try await run(model, "R")
            XCTAssertTrue(completed)
            XCTAssertEqual(calls, "O\(prefix)")
            XCTAssertEqual(try Data(contentsOf: target), payload)
            let (again, _, cached) = try await run(model, "")
            XCTAssertTrue(cached)
            XCTAssertTrue(again.isEmpty)
        }
    }

    func testNonAdvancingFullRepliesExhaustTheAttemptBudget() async throws {
        let model = try artifact()
        let part = GGUFCatalog.partialURL(model)
        let installed = GGUFCatalog.fileURL(model)
        let old = Data([9, 8, 7])
        try old.write(to: installed)
        // A always replays the first range, even if the request moved on.
        for (seed, script) in [(0, "EEE"), (0, "SSS"), (1, "SSS"), (2, "SSS"), (1, "EAE")] {
            let prefix = payload.prefix(seed * 1024)
            try prefix.write(to: part)
            let (calls, progress, ok) = try await run(model, script + "F")
            XCTAssertFalse(ok, script)
            XCTAssertEqual(calls, String(repeating: "O\(seed)", count: GGUFDownloader.attempts), script)
            XCTAssertEqual(progress, String(seed), script)
            XCTAssertEqual(try Data(contentsOf: part), prefix, script)
            XCTAssertEqual(try Data(contentsOf: installed), old, script)
            XCTAssertFalse(GGUFReceipt.matches(model), script)
        }
    }

    func testAdvancingRangesBetweenEmptyRepliesStillComplete() async throws {
        let model = try artifact()
        try payload.prefix(1024).write(to: GGUFCatalog.partialURL(model))
        let (calls, progress, ok) = try await run(model, "EPEPEP")
        XCTAssertTrue(ok)
        XCTAssertEqual(calls, "O1O1C2O2C3O3")
        XCTAssertEqual(progress, "12344")
        XCTAssertEqual(try Data(contentsOf: GGUFCatalog.fileURL(model)), payload)
    }
}

@MainActor
final class DownloadOwnershipVerificationTests: XCTestCase {
    private struct Failure: Error {}

    func testProgressBelongsOnlyToTheCurrentAttempt() async throws {
        let items: [ModelDownloads.Item] = [.parakeet, .parakeetVocabulary, .gguf, .speechDetector, .appleSpeech]
        // AsyncStream.makeStream and Task.yield, Swift reference, checked 2026-12-26.
        for item in items {
            for fail in [false, true] {
                let tracker = ModelDownloads()
                let (callbacks, receive) = AsyncStream<@Sendable (Double) -> Void>.makeStream()
                let first = try XCTUnwrap(tracker.start(item) { report in
                    receive.yield(report)
                    receive.finish()
                    if fail { throw Failure() }
                })
                await first.value
                var iterator = callbacks.makeAsyncIterator()
                let late = await iterator.next()
                let report = try XCTUnwrap(late)
                XCTAssertEqual(tracker.failure(item) is Failure, fail)
                XCTAssertNil(tracker.progress(item))
                let (gate, finish) = AsyncStream<Void>.makeStream()
                let second = try XCTUnwrap(tracker.start(item) { progress in
                    progress(0.25)
                    for await _ in gate { break }
                })
                XCTAssertNil(tracker.start(item) { _ in XCTFail("duplicate work") })
                XCTAssertNil(tracker.failure(item))
                for _ in 0..<1000 where tracker.progress(item) == nil { await Task.yield() }
                XCTAssertEqual(tracker.progress(item), 0.25)
                report(0.875)
                for _ in 0..<1000 where tracker.progress(item) == 0.25 { await Task.yield() }
                XCTAssertEqual(tracker.progress(item), 0.25, "previous attempt changed \(item), failed=\(fail)")
                finish.finish()
                await second.value
                XCTAssertFalse(tracker.isRunning(item))
                XCTAssertNil(tracker.progress(item))
            }
        }
    }
}
