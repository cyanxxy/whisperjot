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

import Darwin
import Foundation
import zlib

/// Only an explicit download action enters here. Inference and readiness
/// checks can read an installed pair, never fetch a missing one.
public actor TinyASRInstaller {
    public static let shared = TinyASRInstaller(
        transfer: ModelTransfer(),
        isAvailable: TinyASRRuntime.isAvailable,
        validate: { try await TinyASRRuntime.shared.validate(model: $0, vad: $1, languages: $2) },
        unload: { await TinyASRRuntime.shared.unload() }
    )

    private typealias Artifact = TinyASRCatalog.Artifact
    private let transfer: ModelTransfer
    private let isAvailable: Bool
    private let validate: @Sendable (URL, URL, [String]) async throws -> Void
    private let unload: @Sendable () async -> Void

    init(
        transfer: ModelTransfer,
        isAvailable: Bool = true,
        validate: @escaping @Sendable (URL, URL, [String]) async throws -> Void,
        unload: @escaping @Sendable () async -> Void
    ) {
        self.transfer = transfer
        self.isAvailable = isAvailable
        self.validate = validate
        self.unload = unload
    }

    enum Failure: LocalizedError {
        case integrity
        case gzip

        var errorDescription: String? {
            "The TinyASR download didn't arrive intact. Retry the download."
        }
    }

    public func install(
        _ pack: TinyASRCatalog.Pack, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try await acquire()
        defer { release() }
        try Task.checkCancellation()
        guard isAvailable else {
            throw TranscriptionError.modelUnavailable(
                model: "tinyasr", detail: "This build has no compatible TinyASR runtime"
            )
        }

        let missing = [pack.model, pack.vad].filter { !$0.expanded.matches($0.fileURL) }
        if missing.isEmpty && TinyASRCatalog.isInstalled(pack) {
            progress(1)
            return
        }

        let staging = TinyASRCatalog.directory.appendingPathComponent(".staging", isDirectory: true)
        try removeIfPresent(staging)
        try FileManager.default.createDirectory(
            at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: staging) }

        let total = missing.reduce(Int64(0)) { $0 + $1.compressed.bytes }
        var completed: Int64 = 0
        for file in missing {
            try Task.checkCancellation()
            try await download(file) { [completed] bytes in
                // Reserve completion for the validated, published pair.
                if completed + bytes < total { progress(Double(completed + bytes) / Double(total)) }
            }
            try Task.checkCancellation()
            try Self.expand(file, to: staging.appendingPathComponent(file.filename))
            completed += file.compressed.bytes
        }

        func candidate(_ file: Artifact) -> URL {
            missing.contains(file) ? staging.appendingPathComponent(file.filename) : file.fileURL
        }
        let model = candidate(pack.model)
        let vad = candidate(pack.vad)
        guard pack.model.expanded.matches(model), pack.vad.expanded.matches(vad) else {
            throw Failure.integrity
        }
        try Task.checkCancellation()
        try await validate(model, vad, pack.languages)
        try Task.checkCancellation()

        // Darwin rename(2) and Foundation .atomic (checked 2026-12-30).
        // Publish the receipt last. Orphaned files from a crash can be
        // verified and reused the next time the user asks to install.
        for file in missing {
            try FileManager.default.createDirectory(
                at: file.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            guard rename(candidate(file).path, file.fileURL.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        try JSONEncoder().encode(pack.receipt).write(to: pack.receiptURL, options: .atomic)
        for file in [pack.model, pack.vad] { try? removeIfPresent(file.partialURL) }
        progress(1)
        await MainActor.run {
            NotificationCenter.default.post(name: .gtSettingDidChange, object: "tinyASRPackInstalled")
        }
    }

    public func remove(_ pack: TinyASRCatalog.Pack) async throws {
        try await acquire()
        defer { release() }
        try Task.checkCancellation()
        let root = TinyASRCatalog.directory
        guard FileManager.default.fileExists(atPath: root.path) else { return }

        // Close admission to new loads before waiting for a running decode.
        // Leave the actual files in place until the model owner is idle.
        try removeIfPresent(pack.receiptURL)
        await unload()
        try removeIfPresent(pack.model.fileURL)
        try removeIfPresent(pack.model.partialURL)
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        if !entries.contains(where: { $0.hasSuffix(".verified.json") }) {
            try removeIfPresent(pack.vad.fileURL)
            try removeIfPresent(pack.vad.partialURL)
        }
        await MainActor.run {
            NotificationCenter.default.post(name: .gtSettingDidChange, object: "tinyASRPackRemoved")
        }
    }

    private func removeIfPresent(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) }
        catch CocoaError.fileNoSuchFile { return }
    }

    private func download(_ file: Artifact, progress: @Sendable (Int64) -> Void) async throws {
        guard let origin = file.downloadURL else { throw Failure.integrity }
        let partial = file.partialURL
        let pin = file.compressed
        var have = GGUFDownloader.size(of: partial) ?? 0
        if have >= pin.bytes && !pin.matches(partial) {
            try removeIfPresent(partial)
            have = 0
        }
        progress(have)
        do {
            try await transfer.download(
                from: origin, to: partial, startingAt: have, bytes: pin.bytes,
                name: file.filename, progress: progress
            )
        } catch ModelTransfer.Failure.cancelled {
            throw CancellationError()
        }
        guard pin.matches(partial) else {
            try removeIfPresent(partial)
            throw Failure.integrity
        }
    }

    /// zlib inflateInit2 / inflate, checked 2026-12-30. Gzip only, one
    /// member, including CRC and trailer. Never size a buffer from ISIZE.
    private static func expand(_ file: Artifact, to destination: URL) throws {
        let input = try Data(contentsOf: file.partialURL, options: .mappedIfSafe)
        guard let length = uInt(exactly: input.count), input.count == file.compressed.bytes else {
            throw Failure.integrity
        }
        var stream = z_stream()
        guard inflateInit2_(&stream, MAX_WBITS + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
        else { throw Failure.gzip }
        defer { inflateEnd(&stream) }

        try Data().write(to: destination, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        var output = Data(count: 64 * 1024)
        try input.withUnsafeBytes { source in
            stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = length
            while true {
                try Task.checkCancellation()
                // One byte of lookahead lets inflate read the trailer when
                // the stream has produced exactly the expected byte count.
                let remaining = file.expanded.bytes - Int64(stream.total_out)
                let capacity = min(output.count, Int(remaining) + 1)
                let result = output.withUnsafeMutableBytes { buffer in
                    stream.next_out = buffer.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(capacity)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                guard result == Z_OK || result == Z_STREAM_END,
                      stream.total_out <= file.expanded.bytes else { throw Failure.gzip }
                try handle.write(contentsOf: output.prefix(capacity - Int(stream.avail_out)))
                if result == Z_STREAM_END { break }
            }
        }
        guard stream.avail_in == 0, stream.total_out == file.expanded.bytes else { throw Failure.gzip }
        try handle.synchronize()
    }

    // Awaiting a fetch or runtime call lets the actor accept another request.
    // Keep ownership across those awaits, including for the shared VAD.
    private var busy = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    private func acquire() async throws {
        guard busy else {
            busy = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiters.append((id, $0)) }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func release() {
        if waiters.isEmpty { busy = false }
        else { waiters.removeFirst().continuation.resume() }
    }
}
