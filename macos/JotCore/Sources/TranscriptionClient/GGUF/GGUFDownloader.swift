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

import Foundation

/// Fetches a pinned GGUF model, resumably, and only lets it become the
/// installed model once it matches its digest.
///
/// This is a port of Hex's downloader (`anomalyco/hex`, `net/download.rs` and
/// `transcription/models.rs` at `fca10828`, MIT), because the shape of it is
/// the lesson: a 900 MB download over a real connection is not one HTTP
/// request. Their decisions, kept here with their reasons:
///
///  - **Pieces, not a stream.** 8 MiB per request with a `Range` header, each
///    with its own timeout. A stall then kills one piece instead of the whole
///    download, and the next attempt resumes from the bytes already on disk.
///  - **Re-resolve the URL on failure.** Hugging Face redirects to a signed
///    CDN link that expires; after a failed piece the original URL is asked
///    again rather than retrying a dead signature.
///  - **Check the range the server actually sent.** A 206 whose
///    `Content-Range` does not start where we asked is refused: appending it
///    would silently corrupt the file, and the digest would only catch that
///    after the whole download.
///  - **A 200 means the server ignored the range**, so only a full-size
///    response can replace the partial.
///  - **Never exceed the pinned size.** A server sending more than promised
///    is a failure, not something to keep reading.
///  - **Verify, then promote.** The bytes are fsynced, renamed atomically,
///    the directory fsynced, and a receipt written — so a crash leaves either
///    the old model or the complete new one, and later launches do not re-hash
///    a gigabyte to know it is good.
///  - **An existing file that fails verification is kept** until its
///    replacement verifies. Deleting it first would leave someone with no
///    model at all because their connection dropped.
public actor GGUFDownloader {
    public static let shared = GGUFDownloader()

    /// Bytes asked for per request.
    static let piece: Int64 = 8 << 20
    /// How long one piece may take. Hex's note: a link slower than about
    /// 27 KB/s fails, which is the right trade — a download that cannot keep
    /// up should say so rather than hang for an hour.
    static let pieceTimeout: TimeInterval = 300
    static let attempts = 3

    /// One HTTP range request. Injected so the retry, resume and
    /// range-mismatch paths can be tested without a network.
    public struct Response: Sendable {
        public var status: Int
        public var body: Data
        /// Where the request actually ended up, after redirects — the CDN URL
        /// to keep using for the next piece.
        public var finalURL: URL
        /// The `Content-Range` header's start offset, when the server sent one.
        public var rangeStart: Int64?
        public var contentEncoding: String?

        public init(status: Int, body: Data, finalURL: URL, rangeStart: Int64?, contentEncoding: String? = nil) {
            self.status = status
            self.body = body
            self.finalURL = finalURL
            self.rangeStart = rangeStart
            self.contentEncoding = contentEncoding
        }
    }

    public typealias Fetch = @Sendable (_ url: URL, _ from: Int64, _ through: Int64) async throws -> Response

    private let transfer: ModelTransfer

    public init(fetch: Fetch? = nil, retryPause: Duration = .seconds(2)) {
        transfer = ModelTransfer(fetch: fetch, retryPause: retryPause)
    }

    public enum Failure: Error, Equatable {
        /// Named for a person, with what to do about it.
        case unreachable(String)
        case rangeMismatch
        case tooMuchData
        /// A response with no bytes in it: accepted silently it would never finish.
        case emptyPiece
        case cancelled
        case install(String)
    }

    /// What to tell someone whose download failed. Hex's wording, because it
    /// names the two things that actually go wrong — a flaky connection, and
    /// a managed network blocking the CDN rather than the site.
    public static let failureAdvice = """
        Check your connection, then retry. On a managed network, ask IT to \
        allow downloads from huggingface.co and its download CDN. Progress is \
        kept, so a retry carries on where this left off.
        """

    // MARK: - Installing

    /// Downloads and installs `artifact`, resuming if a partial is present.
    /// `progress` gets bytes-on-disk over total, on an unspecified task.
    public func install(
        _ artifact: GGUFCatalog.Artifact,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws {
        let directory = GGUFCatalog.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = GGUFCatalog.fileURL(artifact)
        let partial = GGUFCatalog.partialURL(artifact)

        // Already here? A receipt says so without reading a gigabyte.
        if GGUFReceipt.matches(artifact) {
            progress(1)
            return
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            do {
                try GGUFCatalog.validate(destination, against: artifact)
                GGUFReceipt.write(artifact)
                progress(1)
                return
            } catch {
                // Kept, not deleted: its replacement has to verify first.
                Log.transcription.error(
                    "\(artifact.id, privacy: .public) on disk is not the pinned file — replacing it after the new one verifies"
                )
            }
        }

        var have = Self.size(of: partial) ?? 0
        if have > artifact.bytes {
            try? FileManager.default.removeItem(at: partial)
            have = 0
        }
        progress(Double(have) / Double(artifact.bytes))

        if have == artifact.bytes {
            // It finished but never got promoted — maybe we crashed between.
            if (try? promote(partial, to: destination, artifact: artifact)) != nil {
                progress(1)
                await MainActor.run {
                    NotificationCenter.default.post(name: .gtSettingDidChange, object: "ggufModel")
                }
                return
            }
            try? FileManager.default.removeItem(at: partial)
            have = 0
        }

        guard let origin = artifact.downloadURL else {
            throw Failure.install("no download URL for \(artifact.id)")
        }
        try await transfer.download(
            from: origin, to: partial, startingAt: have, bytes: artifact.bytes, name: artifact.displayName
        ) { progress(Double($0) / Double(artifact.bytes)) }
        try promote(partial, to: destination, artifact: artifact)
        progress(1)
        Log.transcription.info("installed \(artifact.id, privacy: .public)")
        await MainActor.run {
            NotificationCenter.default.post(name: .gtSettingDidChange, object: "ggufModel")
        }
    }

    /// Verify, fsync, rename, fsync the directory, record the receipt.
    private func promote(
        _ partial: URL, to destination: URL, artifact: GGUFCatalog.Artifact
    ) throws {
        try GGUFCatalog.validate(partial, against: artifact)
        // The bytes must be durable before the rename, or a crash could
        // leave the name pointing at an incomplete file.
        let handle = try FileHandle(forWritingTo: partial)
        try handle.synchronize()
        try handle.close()
        // `replaceItemAt` needs the destination to exist; for a first install
        // it does not, so a plain move is the right call there.
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: partial)
        } else {
            try FileManager.default.moveItem(at: partial, to: destination)
        }
        // fsync the DIRECTORY so the rename itself is durable, not just the
        // bytes. A directory cannot be opened with `FileHandle`, so this is
        // POSIX — the equivalent of Hex's `sync_directory`.
        let fd = open(GGUFCatalog.directory.path, O_RDONLY)
        if fd >= 0 {
            fsync(fd)
            close(fd)
        }
        GGUFReceipt.write(artifact)
    }

    /// A file's size, read fresh every time.
    ///
    /// NOT `URL.resourceValues`: those are cached per URL instance, so a file
    /// this process is appending to keeps reporting the size it had when the
    /// URL was first asked. That made a resumed download verify against a
    /// stale length and fail every time — the bug this comment exists to
    /// prevent. `FileManager` stats the path.
    static func size(of url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64
    }
}

/// Resumable bytes only. Each model format verifies and publishes its own files.
struct ModelTransfer: Sendable {
    typealias Failure = GGUFDownloader.Failure
    typealias Response = GGUFDownloader.Response
    typealias Fetch = GGUFDownloader.Fetch

    private let fetch: Fetch
    private let retryPause: Duration

    init(fetch: Fetch? = nil, retryPause: Duration = .seconds(2)) {
        self.fetch = fetch ?? Self.urlSessionFetch
        self.retryPause = retryPause
    }

    func download(
        from origin: URL, to partial: URL, startingAt offset: Int64, bytes: Int64, name: String,
        progress: @Sendable (Int64) -> Void
    ) async throws {
        var have = offset
        var url = origin
        var failures = 0
        while have < bytes {
            try Task.checkCancellation()
            let through = min(bytes, have + GGUFDownloader.piece) - 1
            do {
                let response = try await fetch(url, have, through)
                try Task.checkCancellation()
                have = try append(response, to: partial, have: have, bytes: bytes, name: name)
                url = response.finalURL
                progress(have)
                failures = 0
            } catch is CancellationError {
                throw Failure.cancelled
            } catch {
                try Task.checkCancellation()
                failures += 1
                Log.transcription.error(
                    "download piece failed (\(failures, privacy: .public)/\(GGUFDownloader.attempts, privacy: .public)): \(error.localizedDescription, privacy: .public)"
                )
                guard failures < GGUFDownloader.attempts else {
                    // Preserve integrity/protocol failures so Settings can
                    // show its specific "didn't arrive intact" advice instead
                    // of masking them as network unreachability.
                    if let failure = error as? Failure {
                        switch failure {
                        case .rangeMismatch, .tooMuchData, .emptyPiece, .install, .cancelled:
                            throw failure
                        case .unreachable:
                            break
                        }
                    }
                    throw Failure.unreachable(
                        "Couldn't download \(name).\n\n\(GGUFDownloader.failureAdvice)"
                    )
                }
                // A signed CDN link may have expired: ask the original again.
                url = origin
                try await Task.sleep(for: retryPause)
            }
        }
    }

    /// Appends one response to the partial, refusing anything that would
    /// corrupt it. Returns the new byte count on disk.
    private func append(
        _ response: Response, to partial: URL, have: Int64, bytes: Int64, name: String
    ) throws -> Int64 {
        if let encoding = response.contentEncoding,
           encoding.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "identity" {
            throw Failure.rangeMismatch
        }
        switch response.status {
        case 206:
            guard response.rangeStart == have else { throw Failure.rangeMismatch }
            // A 206 that carries nothing leaves the file exactly as it was, so
            // the next pass asks for the same range: a server answering empty
            // pieces would spin here forever. Counting it as a failed piece
            // lets the retry budget end it, which is what every other stall
            // does. (Hex's loop re-reads the file's length each pass and has
            // the same hole; nothing in a dictation is worth an endless loop.)
            guard !response.body.isEmpty else { throw Failure.emptyPiece }
            guard have + Int64(response.body.count) <= bytes else {
                throw Failure.tooMuchData
            }
            let handle: FileHandle
            if FileManager.default.fileExists(atPath: partial.path) {
                handle = try FileHandle(forWritingTo: partial)
                try handle.seekToEnd()
            } else {
                FileManager.default.createFile(atPath: partial.path, contents: nil)
                handle = try FileHandle(forWritingTo: partial)
            }
            defer { try? handle.close() }
            try handle.write(contentsOf: response.body)
            return have + Int64(response.body.count)
        case 200:
            // The server ignored the range and sent the file from the start.
            // Kept rather than refused, because behind a proxy that strips
            // `Range` this is the only way a download completes at all — but
            // note that `URLSession.data(for:)` has the whole body in memory
            // by the time we get here, so a misbehaving proxy costs a spike
            // the size of the model. Hex avoids that by streaming its pieces
            // to disk as they arrive; doing the same here means the fetch
            // handing back a file rather than `Data`.
            guard Int64(response.body.count) <= bytes else { throw Failure.tooMuchData }
            // RFC 9110 §14.2 (checked 2026-12-30) allows ignoring Range.
            // A short replacement could erase resumable bytes and reset
            // the retry budget forever. Refuse it before touching the file.
            guard !response.body.isEmpty else { throw Failure.emptyPiece }
            guard Int64(response.body.count) == bytes else { throw Failure.rangeMismatch }
            try response.body.write(to: partial, options: .atomic)
            return Int64(response.body.count)
        case let status:
            throw Failure.unreachable("Couldn't download \(name) (HTTP \(status)).")
        }
    }

    // MARK: - The real transport

    static func request(_ url: URL, from: Int64, through: Int64) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = GGUFDownloader.pieceTimeout
        request.setValue("bytes=\(from)-\(through)", forHTTPHeaderField: "Range")
        // Named, as Hex names itself: a host that rate-limits or blocks should
        // be able to tell what asked. No version — it would be the only thing
        // this app ever tells a server about itself.
        request.setValue(AppIdentity.displayName, forHTTPHeaderField: "User-Agent")
        // RFC 9110 §12.5.3 and Foundation URLRequest (2026-12-30). Even for a
        // .gz file, ranges and pinned hashes refer to the untransformed bytes.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    private static let urlSessionFetch: Fetch = { url, from, through in
        let request = Self.request(url, from: from, through: through)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw Failure.unreachable("Couldn't reach \(url.host() ?? "the model host").")
        }
        let start = (http.value(forHTTPHeaderField: "Content-Range"))
            .flatMap { header -> Int64? in
                // "bytes 0-8388607/252684608"
                guard header.lowercased().hasPrefix("bytes "),
                      let range = header.split(separator: " ").last,
                      let first = range.split(separator: "-").first
                else { return nil }
                return Int64(first)
            }
        return Response(
            status: http.statusCode,
            body: data,
            finalURL: http.url ?? url,
            rangeStart: start,
            contentEncoding: http.value(forHTTPHeaderField: "Content-Encoding")
        )
    }
}

/// A note that a model file on disk has been verified against its pin, so a
/// launch does not re-hash a gigabyte to find out.
enum GGUFReceipt: Sendable {
    struct Stored: Codable, Equatable {
        var id: String
        var revision: String
        var sha256: String
        var bytes: Int64
    }

    static func url(_ artifact: GGUFCatalog.Artifact) -> URL {
        GGUFCatalog.fileURL(artifact).appendingPathExtension("verified.json")
    }

    /// Whether the receipt vouches for the file that is there now. The size
    /// is re-checked because it is free; the digest is trusted from the
    /// receipt, which is the point of having one.
    static func matches(_ artifact: GGUFCatalog.Artifact) -> Bool {
        guard GGUFDownloader.size(of: GGUFCatalog.fileURL(artifact)) == artifact.bytes,
              let data = try? Data(contentsOf: url(artifact)),
              let stored = try? JSONDecoder().decode(Stored.self, from: data)
        else { return false }
        return stored.id == artifact.id
            && stored.revision == artifact.revision
            && stored.sha256 == artifact.sha256
            && stored.bytes == artifact.bytes
    }

    static func write(_ artifact: GGUFCatalog.Artifact) {
        let stored = Stored(
            id: artifact.id, revision: artifact.revision,
            sha256: artifact.sha256, bytes: artifact.bytes
        )
        guard let data = try? JSONEncoder().encode(stored) else { return }
        try? data.write(to: url(artifact), options: .atomic)
    }

    static func forget(_ artifact: GGUFCatalog.Artifact) {
        try? FileManager.default.removeItem(at: url(artifact))
    }
}
