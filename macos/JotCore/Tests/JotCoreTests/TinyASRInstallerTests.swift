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

import CryptoKit
import XCTest
@testable import JotCore

final class TinyASRInstallerTests: XCTestCase {
    private typealias Catalog = TinyASRCatalog

    // Synthetic single-member gzip files. The first expands to one byte
    // more than the inflater's output buffer.
    private static let english = Data(base64Encoded: "H4sIAAAAAAAA/+3BgQAAAADDINb5S/wgVQEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAMANX3F2xQEAAQA=")!
    private static let persian = Data(base64Encoded: "H4sIAAAAAAAA/wtILSrOTMxTBADRNj6pCAAAAA==")!
    private static let detector = Data(base64Encoded: "H4sIAAAAAAAA/wvOzEktylcEALM06QkHAAAA")!
    private static let modelBytes = Data(repeating: 97, count: 65_537)
    private static let vadBytes = Data("Silero!".utf8)

    private static func pin(_ data: Data) -> Catalog.Pin {
        .init(bytes: Int64(data.count), sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    private static func pack(
        _ id: String = "en-ru-uk", compressed: Data = english, expanded: Data = modelBytes
    ) -> Catalog.Pack {
        Catalog.Pack(
            id: id, languages: id == "fa" ? ["fa"] : ["en", "ru", "uk"],
            model: .init(filename: "\(id).tzf", compressed: pin(compressed), expanded: pin(expanded)),
            vad: .init(filename: "silero_vad.onnx", compressed: pin(detector), expanded: pin(vadBytes))
        )
    }

    private static var fa: Catalog.Pack {
        pack("fa", compressed: persian, expanded: Data("Persian!".utf8))
    }

    override func setUpWithError() throws {
        FileLayout.overrideRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: Catalog.directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        defer { FileLayout.overrideRoot = nil }
        try FileManager.default.removeItem(at: XCTUnwrap(FileLayout.overrideRoot))
    }

    private actor Server {
        enum Mode { case normal, interrupt, wrongOffset, fullRestart, encoded }

        private let mode: Mode
        private let model: Data
        private(set) var requests: [String] = []

        init(_ mode: Mode = .normal, model: Data = TinyASRInstallerTests.english) {
            self.mode = mode
            self.model = model
        }

        func fetch(_ url: URL, from: Int64, through: Int64) throws -> ModelTransfer.Response {
            let name = url.lastPathComponent
            requests.append("\(name)@\(from)")
            let bytes: Data
            switch name {
            case "silero_vad.onnx.gz": bytes = detector
            case "fa.tzf.gz": bytes = persian
            default: bytes = model
            }
            XCTAssertEqual(through, Int64(bytes.count - 1))
            if mode == .interrupt && from > 0 { throw URLError(.networkConnectionLost) }
            if mode == .fullRestart {
                return .init(status: 200, body: bytes, finalURL: url, rangeStart: nil)
            }
            return .init(
                status: 206,
                body: mode == .interrupt ? bytes.prefix(5) : Data(bytes.dropFirst(Int(from))),
                finalURL: url, rangeStart: mode == .wrongOffset ? from + 1 : from,
                contentEncoding: mode == .encoded ? "gzip" : "Identity"
            )
        }
    }

    private static func installer(
        _ server: Server, available: Bool = true,
        validate: @escaping @Sendable (URL, URL, [String]) async throws -> Void = { _, _, _ in },
        unload: @escaping @Sendable () async -> Void = {}
    ) -> TinyASRInstaller {
        TinyASRInstaller(
            transfer: ModelTransfer(fetch: { try await server.fetch($0, from: $1, through: $2) }, retryPause: .zero),
            isAvailable: available, validate: validate, unload: unload
        )
    }

    private func failure(_ installer: TinyASRInstaller, _ pack: Catalog.Pack) async -> any Error {
        do {
            try await installer.install(pack) { _ in }
            XCTFail("Unexpected success")
            return CocoaError(.fileReadUnknown)
        } catch { return error }
    }

    func testPinnedFilesLanguagesAndIdentityRanges() throws {
        XCTAssertEqual(Catalog.revision, "0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239")
        XCTAssertEqual(Catalog.packs.count, 38)
        XCTAssertEqual(Set(Catalog.packs.map(\.id)).count, 38)
        XCTAssertEqual(Set(Catalog.packs.flatMap(\.languages)).count, 94)
        XCTAssertEqual(Catalog.packs.reduce(Int64(0)) { $0 + $1.model.compressed.bytes }, 1_354_486_382)
        XCTAssertEqual(Catalog.packs.reduce(Int64(0)) { $0 + $1.model.expanded.bytes }, 1_557_228_979)
        let en = try XCTUnwrap(Catalog.packs.first { $0.id == "en-ru-uk" })
        XCTAssertEqual(en.downloadBytes, 35_337_796)
        XCTAssertEqual(en.languages, ["en", "ru", "uk"])
        XCTAssertEqual(Catalog.packs.first { $0.id == "fa" }?.model.compressed.bytes, 35_815_690)
        XCTAssertEqual(Catalog.packs.first { $0.id == "zh" }?.languages, ["zh-Hans", "zh-Hant"])
        for pack in Catalog.packs {
            XCTAssertEqual(pack.vad, en.vad)
            XCTAssertFalse(pack.languages.isEmpty)
            XCTAssertEqual(pack.model.filename, pack.id + ".tzf")
            for file in [pack.model, pack.vad] {
                let url = try XCTUnwrap(file.downloadURL)
                XCTAssertEqual(url.absoluteString, "https://huggingface.co/TelegramMessenger/TinyASR/resolve/\(Catalog.revision)/models/\(file.filename).gz")
                let request = ModelTransfer.request(url, from: 4, through: 11)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=4-11")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                for digest in [file.compressed.sha256, file.expanded.sha256] {
                    XCTAssertEqual(digest.count, 64)
                    XCTAssertTrue(digest.allSatisfy(\.isHexDigit))
                }
            }
        }
    }

    func testUnavailableRuntimeBlocksAllDownloads() async {
        let server = Server()
        let error = await failure(Self.installer(server, available: false), Self.pack())
        guard case .modelUnavailable = error as? TranscriptionError else { return XCTFail("\(error)") }
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testConcurrentInstallsShareOneDetectorAndPublishBothReceipts() async throws {
        let server = Server()
        let installer = Self.installer(server)
        let en = Self.pack()
        let fa = Self.fa
        async let first: Void = installer.install(en) { _ in }
        async let second: Void = installer.install(fa) { _ in }
        _ = try await (first, second)
        let requests = await server.requests
        XCTAssertEqual(requests.filter { $0 == "silero_vad.onnx.gz@0" }.count, 1)
        XCTAssertEqual(try Catalog.verifiedFiles(en).vad, try Catalog.verifiedFiles(fa).vad)
        try Data(repeating: 0, count: 8192).write(to: en.receiptURL)
        XCTAssertFalse(Catalog.isInstalled(en))
        XCTAssertTrue(Catalog.isInstalled(fa))
    }

    func testInterruptedDownloadRejectsWrongRangeAndContentCodingThenResumes() async throws {
        let en = Self.pack()
        let first = en.downloadBytes
        _ = await failure(Self.installer(Server(.interrupt)), en)
        for mode in [Server.Mode.wrongOffset, .encoded] {
            let error = await failure(Self.installer(Server(mode)), en)
            XCTAssertEqual(error as? ModelTransfer.Failure, .rangeMismatch)
            XCTAssertEqual(try Data(contentsOf: en.model.partialURL), Self.english.prefix(5))
            XCTAssertEqual(en.downloadBytes, first - 5)
            XCTAssertFalse(Catalog.isInstalled(en))
        }
        let server = Server()
        try await Self.installer(server).install(en) { _ in }
        let requests = await server.requests
        XCTAssertEqual(requests, ["en-ru-uk.tzf.gz@5", "silero_vad.onnx.gz@0"])
        XCTAssertEqual(try Data(contentsOf: Catalog.verifiedFiles(en).model), Self.modelBytes)
    }

    func testFullRestartNativeValidationSharedDetectorAndLastRemoval() async throws {
        let en = Self.pack()
        let fa = Self.fa
        try Self.english.prefix(3).write(to: en.model.partialURL)
        let server = Server(.fullRestart)
        let installer = Self.installer(server, validate: { model, vad, languages in
            let pack = model.lastPathComponent == en.model.filename ? en : fa
            XCTAssertFalse(Catalog.isInstalled(pack))
            XCTAssertEqual(languages, pack.languages)
            XCTAssertEqual(try Data(contentsOf: model), pack == en ? Self.modelBytes : Data("Persian!".utf8))
            XCTAssertEqual(try Data(contentsOf: vad), Self.vadBytes)
        }, unload: {
            XCTAssertFalse(Catalog.isInstalled(en))
            XCTAssertTrue(FileManager.default.fileExists(atPath: en.vad.fileURL.path))
        })
        try await installer.install(en) { _ in }
        XCTAssertEqual(fa.downloadBytes, Int64(Self.persian.count))
        try await installer.install(fa) { _ in }
        try await installer.install(fa) { _ in }
        let requests = await server.requests
        XCTAssertEqual(requests, ["en-ru-uk.tzf.gz@3", "silero_vad.onnx.gz@0", "fa.tzf.gz@0"])
        XCTAssertEqual(fa.downloadBytes, 0)
        XCTAssertEqual(try Catalog.verifiedFiles(en).vad, try Catalog.verifiedFiles(fa).vad)
        try await installer.remove(en)
        XCTAssertFalse(FileManager.default.fileExists(atPath: en.model.fileURL.path))
        XCTAssertNoThrow(try Catalog.verifiedFiles(fa))
        try await installer.remove(fa)
        XCTAssertFalse(FileManager.default.fileExists(atPath: en.vad.fileURL.path))
    }

    func testSubstitutionBadTrailerExtraMemberAndExpandedLimitFailBeforeValidation() async throws {
        let en = Self.pack()
        var changed = Self.english
        changed[changed.endIndex - 8] ^= 1
        let extra = Self.english + Self.persian
        for (pack, body, expected) in [
            (en, changed, TinyASRInstaller.Failure.integrity),
            (Self.pack(compressed: changed), changed, .gzip),
            (Self.pack(compressed: extra), extra, .gzip),
            (Self.pack(expanded: Self.modelBytes.dropLast()), Self.english, .gzip),
            (Self.pack(expanded: Data(repeating: 98, count: Self.modelBytes.count)), Self.english, .integrity),
        ] {
            let installer = Self.installer(Server(model: body), validate: { _, _, _ in XCTFail("Unverified load") })
            let error = await failure(installer, pack)
            XCTAssertEqual(error as? TinyASRInstaller.Failure, expected)
            XCTAssertFalse(Catalog.isInstalled(pack))
            XCTAssertFalse(FileManager.default.fileExists(atPath: pack.receiptURL.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: pack.model.fileURL.path))
        }
    }

    func testRejectedUpdateAndCrashBeforePublicationKeepPreviousPair() async throws {
        let en = Self.pack()
        try await Self.installer(Server()).install(en) { _ in }
        let previous = try Data(contentsOf: en.receiptURL)
        let replacement = Self.pack(compressed: Self.persian, expanded: Data("Persian!".utf8))
        let installer = Self.installer(Server(model: Self.persian), validate: { _, _, _ in
            throw TranscriptionError.modelUnavailable(model: en.id, detail: "Unexpected language list")
        })
        let error = await failure(installer, replacement)
        guard case .modelUnavailable = error as? TranscriptionError else { return XCTFail("\(error)") }
        XCTAssertEqual(try Data(contentsOf: en.receiptURL), previous)
        XCTAssertNoThrow(try Catalog.verifiedFiles(en))

        // Simulate process death after the rename but before the receipt.
        let orphan = replacement.model.fileURL
        try FileManager.default.createDirectory(at: orphan.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("Persian!".utf8).write(to: orphan)
        XCTAssertFalse(Catalog.isInstalled(replacement))
        XCTAssertNoThrow(try Catalog.verifiedFiles(en))
        let server = Server()
        try await Self.installer(server).install(replacement) { _ in }
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertNoThrow(try Catalog.verifiedFiles(replacement))
        XCTAssertFalse(Catalog.isInstalled(en))
    }

    func testNewLoadRehashesBothFilesWhileReadinessChecksOnlySizes() async throws {
        let en = Self.pack()
        let installer = Self.installer(Server())
        try await installer.install(en) { _ in }
        for file in [en.vad, en.model] {
            try Data(repeating: 0, count: Int(file.expanded.bytes)).write(to: file.fileURL)
            XCTAssertTrue(Catalog.isInstalled(en))
            XCTAssertThrowsError(try Catalog.verifiedFiles(en)) { error in
                guard case .modelUnavailable = error as? TranscriptionError else { return XCTFail("\(error)") }
            }
            try Data().write(to: file.fileURL)
            XCTAssertFalse(Catalog.isInstalled(en))
            try await installer.install(en) { _ in }
            XCTAssertNoThrow(try Catalog.verifiedFiles(en))
        }
    }

    func testCancellationBetweenFilesKeepsCompressedBytesForRetry() async throws {
        let en = Self.pack()
        let server = Server()
        let installer = Self.installer(server)
        let task = Task {
            try await installer.install(en) { fraction in
                if fraction > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            XCTAssertFalse(Catalog.isInstalled(en))
            XCTAssertEqual(try Data(contentsOf: en.model.partialURL), Self.english)
        }
        let before = await server.requests
        XCTAssertEqual(before, ["en-ru-uk.tzf.gz@0"])
        try await installer.install(en) { _ in }
        let after = await server.requests
        XCTAssertEqual(after, ["en-ru-uk.tzf.gz@0", "silero_vad.onnx.gz@0"])
        XCTAssertNoThrow(try Catalog.verifiedFiles(en))
    }

    @MainActor
    func testPerPackProgressAndCancellationAreIndependent() async throws {
        let tracker = ModelDownloads()
        let en = ModelDownloads.Item.tinyASR("en-ru-uk")
        let fa = ModelDownloads.Item.tinyASR("fa")
        let (first, _) = AsyncStream<Void>.makeStream()
        let (second, finish) = AsyncStream<Void>.makeStream()
        let firstTask = try XCTUnwrap(tracker.start(en) { report in
            report(0.25)
            for await _ in first { break }
            try Task.checkCancellation()
        })
        let secondTask = try XCTUnwrap(tracker.start(fa) { report in
            report(0.75)
            for await _ in second { break }
        })
        for _ in 0..<1000 where tracker.progress(en) == nil || tracker.progress(fa) == nil { await Task.yield() }
        XCTAssertEqual(tracker.progress(en), 0.25)
        XCTAssertEqual(tracker.progress(fa), 0.75)
        tracker.cancel(en)
        await firstTask.value
        XCTAssertNil(tracker.progress(en))
        XCTAssertNil(tracker.failure(en))
        XCTAssertFalse(tracker.isRunning(en))
        XCTAssertTrue(tracker.isRunning(fa))
        XCTAssertEqual(tracker.progress(fa), 0.75)
        finish.finish()
        await secondTask.value
    }
}
