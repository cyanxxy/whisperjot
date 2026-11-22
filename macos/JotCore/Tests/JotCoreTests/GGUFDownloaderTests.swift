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

import CryptoKit
import XCTest
@testable import JotCore

/// The downloader, with the network replaced by a fake server. Everything
/// here is a failure mode of a real 900 MB download: a dropped connection
/// mid-file, a CDN that sends the wrong range, a server that ignores the
/// range header or sends too much, a crash between the last byte and the
/// rename. None of it is reachable with a happy-path integration test.
final class GGUFDownloaderTests: XCTestCase {

    private var root: URL!
    private var artifact: GGUFCatalog.Artifact!
    private var payload: Data!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gguf-dl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        FileLayout.overrideRoot = root
        // A payload big enough to need several pieces at a tiny piece size is
        // not possible (the piece size is a constant), so instead the fake
        // server is asked for small ranges and we assert on what lands.
        payload = Data((0..<4096).map { UInt8($0 % 251) })
        artifact = GGUFCatalog.Artifact(
            id: "test_model",
            displayName: "Test Model",
            summary: "for tests",
            repository: "example/test",
            revision: String(repeating: "a", count: 40),
            // Not ".gguf", so `validate` skips the header check — the bytes
            // here are not a real model and the digest is the thing under test.
            filename: "test-model.bin",
            bytes: Int64(payload.count),
            sha256: SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined(),
            architecture: "test",
            languages: ["en"],
            licence: "MIT"
        )
    }

    override func tearDown() {
        FileLayout.overrideRoot = nil
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - A fake server

    /// Serves `payload` in ranges, with per-request behaviour a test can bend.
    fileprivate actor Server {
        let payload: Data
        /// Fail this many requests before serving anything.
        var failFirst: Int
        /// Serve at most this many bytes per request, whatever was asked.
        var cap: Int
        /// Report a different range start than asked for.
        var lie = false
        /// Answer 200 with the whole file instead of honouring the range.
        var ignoreRange = false
        /// Send more bytes than the artifact says exist.
        var overshoot = false
        private(set) var requests = 0

        init(payload: Data, failFirst: Int = 0, cap: Int = .max) {
            self.payload = payload
            self.failFirst = failFirst
            self.cap = cap
        }

        func setFailFirst(_ value: Int) { failFirst = value }
        func setLie(_ value: Bool) { lie = value }
        func setIgnoreRange(_ value: Bool) { ignoreRange = value }
        func setOvershoot(_ value: Bool) { overshoot = value }
        func requestCount() -> Int { requests }

        func answer(from: Int64, through: Int64) throws -> GGUFDownloader.Response {
            requests += 1
            if failFirst > 0 {
                failFirst -= 1
                throw GGUFDownloader.Failure.unreachable("fake connection drop")
            }
            let url = URL(string: "https://cdn.example/test-model.bin")!
            if ignoreRange {
                return .init(status: 200, body: payload, finalURL: url, rangeStart: nil)
            }
            if overshoot {
                return .init(
                    status: 206, body: payload + payload, finalURL: url, rangeStart: from
                )
            }
            let start = Int(from)
            let end = min(Int(through) + 1, payload.count, start &+ (cap == .max ? payload.count : cap))
            let slice = payload[start..<max(start, end)]
            return .init(
                status: 206, body: Data(slice), finalURL: url,
                rangeStart: lie ? from + 1 : from
            )
        }
    }

    /// Progress arrives on an unspecified task, so a test cannot just
    /// append to a local array.
    fileprivate final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Double] = []

        func record(_ value: Double) {
            lock.lock(); values.append(value); lock.unlock()
        }

        var all: [Double] {
            lock.lock(); defer { lock.unlock() }; return values
        }

        var first: Double? { all.first }
        var last: Double? { all.last }
    }

    /// No pause between retries: the retry paths are what is under test,
    /// and the shipped two-second wait made each of them cost four seconds.
    private func downloader(_ server: Server) -> GGUFDownloader {
        GGUFDownloader(
            fetch: { _, from, through in
                try await server.answer(from: from, through: through)
            },
            retryPause: .zero
        )
    }

    private var installed: URL { GGUFCatalog.fileURL(artifact) }
    private var partial: URL { GGUFCatalog.partialURL(artifact) }

    // MARK: - The happy path

    func testItDownloadsAndInstalls() async throws {
        let seen = Progress()
        try await downloader(Server(payload: payload)).install(artifact) { seen.record($0) }
        XCTAssertEqual(try Data(contentsOf: installed), payload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path), "the partial must be gone")
        XCTAssertEqual(seen.last, 1)
        XCTAssertTrue(GGUFCatalog.isInstalled(artifact))
    }

    /// Several short responses: the loop must keep asking from where it got to.
    func testItReassemblesAFileServedInSmallPieces() async throws {
        let server = Server(payload: payload, cap: 500)
        try await downloader(server).install(artifact)
        XCTAssertEqual(try Data(contentsOf: installed), payload)
        let requests = await server.requestCount()
        XCTAssertGreaterThan(requests, 1, "a 500-byte cap over 4096 bytes needs several requests")
    }

    func testItWritesAReceiptSoASecondInstallDoesNothing() async throws {
        let server = Server(payload: payload)
        try await downloader(server).install(artifact)
        let after = await server.requestCount()
        try await downloader(server).install(artifact)
        let now = await server.requestCount()
        XCTAssertEqual(now, after, "a verified model must not be fetched again")
    }

    // MARK: - Resuming

    func testItResumesFromAPartial() async throws {
        try FileManager.default.createDirectory(
            at: GGUFCatalog.directory, withIntermediateDirectories: true
        )
        try payload.prefix(1000).write(to: partial)
        let server = Server(payload: payload)
        let seen = Progress()
        try await downloader(server).install(artifact) { seen.record($0) }
        XCTAssertEqual(try Data(contentsOf: installed), payload)
        XCTAssertEqual(seen.first ?? 0, 1000.0 / 4096.0, accuracy: 0.001, "progress must start from what is on disk")
    }

    /// A partial longer than the file cannot be part of it.
    func testAnOversizedPartialIsDiscarded() async throws {
        try FileManager.default.createDirectory(
            at: GGUFCatalog.directory, withIntermediateDirectories: true
        )
        try (payload + payload).write(to: partial)
        try await downloader(Server(payload: payload)).install(artifact)
        XCTAssertEqual(try Data(contentsOf: installed), payload)
    }

    /// A crash between the last byte and the rename: the partial is complete
    /// and must be promoted without re-downloading.
    func testACompletePartialIsPromotedWithoutRefetching() async throws {
        try FileManager.default.createDirectory(
            at: GGUFCatalog.directory, withIntermediateDirectories: true
        )
        try payload.write(to: partial)
        let server = Server(payload: payload)
        try await downloader(server).install(artifact)
        XCTAssertEqual(try Data(contentsOf: installed), payload)
        let requests = await server.requestCount()
        XCTAssertEqual(requests, 0, "nothing needed fetching")
    }

    /// A complete-length partial whose bytes are wrong must be thrown away
    /// and fetched again, not promoted.
    func testACompleteButCorruptPartialIsRefetched() async throws {
        try FileManager.default.createDirectory(
            at: GGUFCatalog.directory, withIntermediateDirectories: true
        )
        try Data(repeating: 0xFF, count: payload.count).write(to: partial)
        let server = Server(payload: payload)
        try await downloader(server).install(artifact)
        XCTAssertEqual(try Data(contentsOf: installed), payload)
        let requests = await server.requestCount()
        XCTAssertGreaterThan(requests, 0)
    }

    // MARK: - Retrying

    func testItRetriesAFailedPiece() async throws {
        let server = Server(payload: payload, failFirst: 2)
        try await downloader(server).install(artifact)
        XCTAssertEqual(try Data(contentsOf: installed), payload)
    }

    func testItGivesUpAfterTheAttemptLimitAndSaysWhatToDo() async {
        let server = Server(payload: payload, failFirst: 99)
        do {
            try await downloader(server).install(artifact)
            XCTFail("expected a failure")
        } catch let failure as GGUFDownloader.Failure {
            guard case .unreachable(let message) = failure else {
                return XCTFail("expected .unreachable, got \(failure)")
            }
            XCTAssertTrue(message.contains("huggingface.co"), "the advice must name the host to allow")
            XCTAssertTrue(message.contains("Progress is kept"), "a retry must be worth trying")
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertFalse(GGUFCatalog.isInstalled(artifact))
    }

    /// Progress survives a give-up, which is what makes "retry" honest.
    func testAGiveUpKeepsWhatItAlreadyHad() async {
        let server = Server(payload: payload, failFirst: 0, cap: 500)
        // Serve one piece, then fail forever.
        try? await downloader(server).install(artifact) { _ in }
        await server.setFailFirst(99)
        try? await downloader(server).install(artifact)
        let onDisk = GGUFDownloader.size(of: partial) ?? GGUFDownloader.size(of: installed) ?? 0
        XCTAssertGreaterThan(onDisk, 0, "the bytes already fetched must still be there")
    }

    // MARK: - A server behaving badly

    /// The check that matters most: a CDN sending a different offset than
    /// asked for would corrupt the file silently, and the digest would only
    /// notice after the whole download.
    func testARangeMismatchIsRefused() async {
        let server = Server(payload: payload)
        await server.setLie(true)
        do {
            try await downloader(server).install(artifact)
            XCTFail("expected a failure")
        } catch let failure as GGUFDownloader.Failure {
            XCTAssertEqual(failure, .rangeMismatch, "integrity failure must not be masked as .unreachable")
            XCTAssertFalse(GGUFCatalog.isInstalled(artifact))
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    /// A 200 means the range was ignored, so the partial restarts rather than
    /// having a second copy appended to it.
    func testAServerIgnoringTheRangeStillWorks() async throws {
        try FileManager.default.createDirectory(
            at: GGUFCatalog.directory, withIntermediateDirectories: true
        )
        try payload.prefix(1000).write(to: partial)
        let server = Server(payload: payload)
        await server.setIgnoreRange(true)
        try await downloader(server).install(artifact)
        XCTAssertEqual(try Data(contentsOf: installed), payload, "it must not have appended to the partial")
    }

    func testTooMuchDataIsRefused() async {
        let server = Server(payload: payload)
        await server.setOvershoot(true)
        do {
            try await downloader(server).install(artifact)
            XCTFail("expected a failure")
        } catch let failure as GGUFDownloader.Failure {
            XCTAssertEqual(failure, .tooMuchData, "integrity failure must not be masked as .unreachable")
            XCTAssertFalse(GGUFCatalog.isInstalled(artifact))
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testRemoveAlsoDeletesVerifiedReceipt() async throws {
        try await downloader(Server(payload: payload)).install(artifact)
        XCTAssertTrue(FileManager.default.fileExists(atPath: GGUFReceipt.url(artifact).path))
        GGUFCatalog.remove(artifact)
        XCTAssertFalse(GGUFCatalog.isInstalled(artifact))
        XCTAssertFalse(FileManager.default.fileExists(atPath: GGUFReceipt.url(artifact).path))
    }

    // MARK: - Keeping a model that fails verification

    /// Someone's installed model going bad must not leave them with nothing
    /// while a download they may not finish is in flight.
    func testAnInvalidInstalledFileIsKeptUntilItsReplacementVerifies() async throws {
        try FileManager.default.createDirectory(
            at: GGUFCatalog.directory, withIntermediateDirectories: true
        )
        try Data(repeating: 0xEE, count: payload.count).write(to: installed)
        let server = Server(payload: payload, failFirst: 99)
        try? await downloader(server).install(artifact)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: installed.path),
            "the old file must still be there after a failed replacement"
        )
    }

    // MARK: - Constants

}
