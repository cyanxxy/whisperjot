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
import Foundation

/// What a downloaded on-device model looked like when it first worked, so a
/// later change to it is noticed before a dictation runs into it.
///
/// What this is not: a publisher's hash. A Core ML model is a directory of
/// compiled bundles, and neither FluidAudio nor NVIDIA publishes a digest for
/// the set, so there is nothing to check a fresh download *against*. (Hex can
/// pin a digest because a GGUF model is one file whose SHA-256 its publisher
/// states; `docs/` records that difference.) FluidAudio does pin its
/// repository to an immutable commit, so what arrives is reproducible — it is
/// the bytes on this disk afterwards that are not guaranteed.
///
/// So this is trust-on-first-use: record the tree once it has loaded and
/// transcribed, then verify it. That catches the cases that actually bite —
/// a download truncated by a dropped connection or a full disk, a bundle half
/// written by a crash, a file damaged later, a model directory edited by
/// something else — all of which pass FluidAudio's own `modelsExist` check,
/// because that only looks at file names.
///
/// The receipt lives in Jot's Application Support, never in FluidAudio's
/// cache: nothing here writes to, moves or deletes anything in a folder we do
/// not own.
public enum LocalModelReceipt {

    /// Files above this size are hashed over their first and last megabyte
    /// plus their length, not in full. An encoder weight file is hundreds of
    /// megabytes and hashing all of it would add seconds to a download that
    /// has just finished; truncation and partial writes both change one of
    /// those three.
    static let fullHashLimit = 8 * 1024 * 1024
    static let sampleSize = 1024 * 1024

    public struct Entry: Codable, Equatable, Sendable {
        public var path: String
        public var bytes: Int
        public var digest: String
    }

    public struct Receipt: Codable, Equatable, Sendable {
        public var variant: String
        public var recordedAt: Date
        public var entries: [Entry]
    }

    public enum Verdict: Equatable, Sendable {
        /// The tree matches what was recorded.
        case ok
        /// Nothing recorded yet — the usual state right after an upgrade, and
        /// never a reason to refuse a dictation.
        case unrecorded
        /// The model directory is not there at all.
        case absent
        /// Recorded, and the tree has changed. Carries the paths, capped, for
        /// the log.
        case changed([String])
    }

    // MARK: - Where

    static var directory: URL {
        FileLayout.appSupportRoot.appendingPathComponent("ModelReceipts", isDirectory: true)
    }

    static func receiptURL(variant: String) -> URL {
        directory.appendingPathComponent("\(variant).json")
    }

    // MARK: - Recording

    /// Walks `modelDirectory` and stores what it found. Called after a
    /// download has loaded successfully — recording a tree that has never
    /// worked would pin a broken one.
    @discardableResult
    public static func record(variant: String, modelDirectory: URL) -> Bool {
        guard let entries = scan(modelDirectory) else {
            Log.transcription.error("could not read \(variant, privacy: .public) to record a receipt")
            return false
        }
        let receipt = Receipt(variant: variant, recordedAt: Date(), entries: entries)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(receipt).write(to: receiptURL(variant: variant), options: .atomic)
            Log.transcription.info(
                "recorded \(entries.count, privacy: .public) files for \(variant, privacy: .public)"
            )
            return true
        } catch {
            // A receipt we could not write costs nothing today: verification
            // reads `.unrecorded` and lets the model run.
            Log.transcription.error("could not write \(variant, privacy: .public) receipt: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    // MARK: - Verifying

    public static func verify(variant: String, modelDirectory: URL) -> Verdict {
        guard FileManager.default.fileExists(atPath: modelDirectory.path) else { return .absent }
        guard let data = try? Data(contentsOf: receiptURL(variant: variant)) else { return .unrecorded }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let receipt = try? decoder.decode(Receipt.self, from: data) else { return .unrecorded }
        guard let found = scan(modelDirectory) else { return .absent }
        // Not `uniqueKeysWithValues`: that traps on a duplicate path, and the
        // receipt comes off disk, where a truncated or edited file can hold
        // anything. A damaged receipt must read as a changed model, never
        // crash a dictation.
        let recorded = Dictionary(receipt.entries.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let current = Dictionary(found.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        var changed: [String] = []
        for (path, entry) in recorded where current[path] != entry {
            changed.append(path)
        }
        // A file the receipt never saw is a change too: something wrote into
        // the model directory.
        for path in current.keys where recorded[path] == nil {
            changed.append(path)
        }
        guard changed.isEmpty else { return .changed(changed.sorted().prefix(10).map { $0 }) }
        return .ok
    }

    /// Forgets a receipt, for a model being removed or re-downloaded.
    public static func forget(variant: String) {
        try? FileManager.default.removeItem(at: receiptURL(variant: variant))
    }

    // MARK: - Scanning

    /// Every regular file under `root`, by path relative to it, sorted.
    /// nil when the directory cannot be read at all.
    static func scan(_ root: URL) -> [Entry]? {
        let manager = FileManager.default
        guard let walker = manager.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        let base = components(of: root)
        var entries: [Entry] = []
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true else { continue }
            guard let relative = relativePath(of: url, under: base) else { continue }
            guard let digest = digest(of: url, bytes: values?.fileSize ?? 0) else { continue }
            entries.append(Entry(path: relative, bytes: values?.fileSize ?? 0, digest: digest))
        }
        guard !entries.isEmpty else { return nil }
        return entries.sorted { $0.path < $1.path }
    }

    /// A URL's path components, with symlinks resolved.
    ///
    /// Both sides have to be resolved before they are compared: a directory
    /// enumerator reports the real path (`/private/var/…`) while the root it
    /// was given may be the symlinked one (`/var/…`), and subtracting one
    /// from the other as strings silently produces nonsense paths. The
    /// receipt is keyed by these, so getting it wrong makes every file look
    /// changed.
    static func components(of url: URL) -> [String] {
        url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
    }

    /// `url`'s path relative to `base`, or nil when it is not under it.
    static func relativePath(of url: URL, under base: [String]) -> String? {
        let parts = components(of: url)
        guard parts.count > base.count, Array(parts.prefix(base.count)) == base else { return nil }
        return parts.dropFirst(base.count).joined(separator: "/")
    }

    /// SHA-256 of an entire file, streamed a megabyte at a time.
    ///
    /// Separate from `digest(of:bytes:)`, which samples: this is for a file
    /// whose publisher states its digest, where only the real thing will do
    /// (`GGUFCatalog.validate`). It reads the whole file, so it belongs after
    /// a download and never on a launch path.
    public static func sha256(of url: URL) throws -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// SHA-256 of the whole file when it is small, else of its first and last
    /// megabyte with its length mixed in.
    static func digest(of url: URL, bytes: Int) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        hasher.update(data: Data(String(bytes).utf8))
        do {
            if bytes <= fullHashLimit {
                while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                    hasher.update(data: chunk)
                }
            } else {
                if let head = try handle.read(upToCount: sampleSize) { hasher.update(data: head) }
                try handle.seek(toOffset: UInt64(max(0, bytes - sampleSize)))
                if let tail = try handle.read(upToCount: sampleSize) { hasher.update(data: tail) }
            }
        } catch {
            return nil
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
