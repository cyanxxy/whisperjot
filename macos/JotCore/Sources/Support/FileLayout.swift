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

import Darwin
import Foundation
import Synchronization

/// Where everything lives on disk. One folder per dictation, Superwhisper-proven
/// layout: audio.caf (crash-safe master), audio.flac (upload copy, M3+), meta.json.
public enum FileLayout {
    /// Test hook: unit tests MUST sandbox here — the suite once wrote failed-
    /// session folders straight into the user's real History.
    ///
    /// Locked rather than a plain `static var` so Swift 6 can see that the one
    /// mutable thing in this type is safe to touch from any thread.
    public static var overrideRoot: URL? {
        get { lockedOverrideRoot.withLock { $0 } }
        set { lockedOverrideRoot.withLock { $0 = newValue } }
    }

    private static let lockedOverrideRoot = Mutex<URL?>(nil)

    public static var appSupportRoot: URL {
        if let overrideRoot { return overrideRoot }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(AppIdentity.storageFolderName, isDirectory: true)
    }

    public static var recordingsRoot: URL {
        appSupportRoot.appendingPathComponent("recordings", isDirectory: true)
    }

    /// Hold until process exit. The file lives beside the data folder so the
    /// first launch can still move a legacy folder into place. Never unlink
    /// it while locked, or the next process could lock a different inode.
    public static func acquireInstanceLock() throws -> FileHandle? {
        let root = appSupportRoot
        let parent = root.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let lock = parent.appendingPathComponent(".\(root.lastPathComponent).lock")
        // Darwin open(2) and Foundation FileHandle, checked 2026-12-30.
        // O_EXLOCK claims ownership atomically, including after a crash.
        let descriptor = open(lock.path, O_RDWR | O_CREAT | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            let code = errno
            if code == EWOULDBLOCK { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    /// Shared timestamp format for session folder names (`yyyyMMdd-HHmmss-<id>`).
    static func sessionDateFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }

    /// Lists session subdirectories inside `root` (defaults to `recordingsRoot`).
    public static func sessionFolders(in root: URL = recordingsRoot) -> [URL] {
        (try? listSessionFolders(in: root)) ?? []
    }

    /// Deletion must distinguish an empty library from a failed directory read.
    static func listSessionFolders(in root: URL) throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil
            ).filter(\.hasDirectoryPath)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    /// Creates (if needed) and returns a fresh session folder. Name is
    /// timestamp-prefixed for human sortability in Finder.
    public static func makeSessionFolder(id: UUID, now: Date = Date()) throws -> URL {
        let name = "\(sessionDateFormatter().string(from: now))-\(id.uuidString.prefix(8))"
        let url = recordingsRoot.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    public static func audioCAF(in folder: URL) -> URL { folder.appendingPathComponent("audio.caf") }

    enum AudioAvailability { case available, missing, unreadable }

    // Foundation URLResourceValues and CocoaError (2026-12-30). A failed
    // metadata read must not permanently remove a recording from the queue.
    static func audioAvailability(in folder: URL) -> AudioAvailability {
        do {
            let values = try audioCAF(in: folder).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            return values.isRegularFile == true && (values.fileSize ?? 0) > 0 ? .available : .unreadable
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return .missing
        } catch {
            return .unreadable
        }
    }

    public static func hasAudio(in folder: URL) -> Bool {
        audioAvailability(in: folder) == .available
    }

    /// Duration estimate from CAF byte size (16kHz mono Int16 ≈ 32,000 B/s) — for
    /// crash-recovered sessions whose meta never got a duration (audit #7).
    public static func estimatedDuration(ofCAF url: URL) -> Double? {
        guard let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
              bytes > 4096 else { return nil }
        return Double(bytes) / 32_000
    }
    public static func audioFLAC(in folder: URL) -> URL { folder.appendingPathComponent("audio.flac") }
    public static func metaJSON(in folder: URL) -> URL { folder.appendingPathComponent("meta.json") }
}
