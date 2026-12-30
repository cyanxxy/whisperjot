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
import GRDB

/// Queryable index over the session folders (which remain the source of truth —
/// meta.json per folder). The DB makes History fast to search and stats cheap.
public struct DictationRecord: Codable, Equatable, Identifiable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "dictation"

    public var id: String
    public var folder: String
    public var startedAt: Date
    public var status: String
    public var targetAppName: String?
    public var targetAppBundleID: String?
    public var durationSeconds: Double?
    public var rawTranscript: String?
    public var cleanedTranscript: String?
    public var errorCode: String?
    public var errorMessage: String?
    public var pipelineSeconds: Double?

    public var displayText: String {
        cleanedTranscript ?? rawTranscript ?? ""
    }

    public var folderURL: URL {
        URL(fileURLWithPath: folder, isDirectory: true)
    }

    /// Whether words may be missing from the transcript (`SessionMeta.isPartial`).
    public var isPartial: Bool { rawTranscript != nil && errorCode == SessionMeta.partialTranscriptCode }

    public init(meta: SessionMeta, folder: URL) {
        self.id = meta.id.uuidString
        self.folder = folder.path
        self.startedAt = meta.startedAt
        self.status = meta.status.rawValue
        self.targetAppName = meta.targetAppName
        self.targetAppBundleID = meta.targetAppBundleID
        self.durationSeconds = meta.audioDurationSeconds
        self.rawTranscript = meta.rawTranscript
        self.cleanedTranscript = meta.cleanedTranscript
        self.errorCode = meta.errorCode
        // The folder keeps a stable budget source. The UI only sees local
        // instructions, never a provider's response or an internal identifier.
        if (meta.errorCode == "account_action" || meta.errorCode == "retry_after"),
           let budget = meta.errorMessage.flatMap(OpenRouter.Budget.init(rawValue:)) {
            self.errorMessage = budget.guidance
        } else {
            self.errorMessage = meta.errorMessage
        }
        self.pipelineSeconds = meta.pipelineSeconds
    }
}

public extension Notification.Name {
    /// Posted after any HistoryStore write so an open History pane refreshes as
    /// dictations land, retries drain, or rows are deleted — no polling.
    static let gtHistoryDidChange = Notification.Name("com.ammaar.jot.history-changed")
}

public final class HistoryStore: @unchecked Sendable {
    private let queue: DatabaseQueue

    private static func notifyChanged() {
        NotificationCenter.default.post(name: .gtHistoryDidChange, object: nil)
    }

    public init(databaseURL: URL) throws {
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        queue = try Self.openOrRecreate(at: databaseURL)
        try migrate()
    }

    /// A corrupt index must not disable history/recovery forever — the folders
    /// are the source of truth, so quarantine and rebuild (audit L6).
    private static var configuration: Configuration {
        var config = Configuration()
        // WAL + NORMAL: the folders are the source of truth and reindex() rebuilds
        // the index from them, so a rollback journal's per-write fsync buys
        // nothing but launch stalls (17.6ms → 4.9ms measured on 47 sessions).
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA journal_mode = WAL")
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
        }
        return config
    }

    private static func openOrRecreate(at databaseURL: URL) throws -> DatabaseQueue {
        do {
            let queue = try DatabaseQueue(path: databaseURL.path, configuration: configuration)
            // Probe readability so corruption surfaces here, not at first query.
            _ = try queue.read { db in try Int.fetchOne(db, sql: "PRAGMA schema_version") }
            return queue
        } catch {
            Log.history.error("HistoryStore: open failed (\(error)) — quarantining and recreating index")
            let quarantine = databaseURL.deletingPathExtension()
                .appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970)).sqlite")
            // The WAL and its index go with the file they belong to. Left
            // behind, the old log can be replayed into the new empty file —
            // "overwriting a database file without also deleting any hot
            // journal" is one of SQLite's listed ways to corrupt a database
            // (sqlite.org/howtocorrupt.html, read 2026-12-04).
            for suffix in ["", "-wal", "-shm", "-journal"] {
                let file = URL(fileURLWithPath: databaseURL.path + suffix)
                guard FileManager.default.fileExists(atPath: file.path) else { continue }
                do {
                    try FileManager.default.moveItem(at: file, to: URL(fileURLWithPath: quarantine.path + suffix))
                } catch {
                    Log.history.error("HistoryStore: could not quarantine \(file.lastPathComponent, privacy: .public): \(error)")
                }
            }
            return try DatabaseQueue(path: databaseURL.path, configuration: configuration)
        }
    }

    public static func standard() throws -> HistoryStore {
        try HistoryStore(databaseURL: FileLayout.appSupportRoot.appendingPathComponent("history.sqlite"))
    }

    private func migrate() throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.create(table: DictationRecord.databaseTableName) { t in
                t.primaryKey("id", .text)
                t.column("folder", .text).notNull()
                t.column("startedAt", .datetime).notNull().indexed()
                t.column("status", .text).notNull().indexed()
                t.column("targetAppName", .text)
                t.column("targetAppBundleID", .text)
                t.column("durationSeconds", .double)
                t.column("rawTranscript", .text)
                t.column("cleanedTranscript", .text)
                t.column("errorCode", .text)
                t.column("pipelineSeconds", .double)
            }
        }
        migrator.registerMigration("v2-errorMessage") { db in
            try db.alter(table: DictationRecord.databaseTableName) { t in
                t.add(column: "errorMessage", .text)
            }
        }
        try migrator.migrate(queue)
    }

    // MARK: - Writes

    /// Writes meta.json and indexes it — unless the session folder is gone.
    /// Background paths (retry drain, crash recovery) finish long after they
    /// started; if the user deleted the row meanwhile, meta.write fails on the
    /// missing folder but upsert would re-insert it as a ghost row with no
    /// audio and no meta behind it.
    @discardableResult
    public func persist(meta: SessionMeta, folder: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: folder.path) else {
            Log.history.info("HistoryStore: \(meta.id, privacy: .public) was deleted mid-flight — not re-indexing it")
            return false
        }
        // Reindex reads the file. Never publish an update only SQLite knows about.
        guard meta.write(to: folder) else { return false }
        upsert(meta: meta, folder: folder)
        return true
    }

    /// The user's own correction of a transcript. meta.json is the source of
    /// truth (reindex rebuilds from it), so the fix goes there first. The raw
    /// transcript is kept as the model produced it.
    @discardableResult
    public func updateTranscript(of record: DictationRecord, to text: String) -> Bool {
        guard var meta = SessionMeta.read(from: record.folderURL) else {
            Log.history.error("HistoryStore: no meta for \(record.id, privacy: .public) — correction not saved")
            return false
        }
        // When only SQLite has the first transcript, take its completeness
        // flag too. Otherwise Never can purge the missing words after a fix.
        if meta.rawTranscript == nil {
            meta.rawTranscript = record.rawTranscript
            if record.isPartial { meta.errorCode = SessionMeta.partialTranscriptCode }
        }
        meta.cleanedTranscript = text
        meta.correctionID = UUID()
        guard meta.write(to: record.folderURL) else { return false }
        upsert(meta: meta, folder: record.folderURL)
        return true
    }

    public func upsert(meta: SessionMeta, folder: URL) {
        let record = DictationRecord(meta: meta, folder: folder)
        do {
            try queue.write { db in
                try record.save(db)
            }
            Self.notifyChanged()
        } catch {
            Log.history.error("HistoryStore: upsert failed: \(error)")
        }
    }

    @discardableResult
    public func delete(id: String, removeFolder: Bool) -> Bool {
        do {
            if removeFolder, let record = try record(id: id), !Self.removeFolder(record.folderURL) {
                return false
            }
            _ = try queue.write { db in try DictationRecord.deleteOne(db, key: id) }
            Self.notifyChanged()
            return true
        } catch {
            Log.history.error("HistoryStore: delete failed: \(error)")
            return false
        }
    }

    @discardableResult
    public func deleteAll(removeFolders: Bool, sparing activeFolder: URL? = nil) -> Bool {
        do {
            let removed = removeFolders ? try Self.removeRecordings(sparing: activeFolder) : true
            try queue.write { db in
                if removed {
                    try DictationRecord.deleteAll(db)
                } else {
                    // A folder that could not move would come back at launch.
                    for record in try DictationRecord.fetchAll(db)
                    where !FileManager.default.fileExists(atPath: record.folder) {
                        try DictationRecord.deleteOne(db, key: record.id)
                    }
                }
            }
            Self.notifyChanged()
            return removed
        } catch {
            Log.history.error("HistoryStore: deleteAll failed: \(error)")
            return false
        }
    }

    /// Sweeps even hidden sessions, including when the index is unavailable.
    @discardableResult
    public static func sweepRecordingFolders(sparing activeFolder: URL? = nil) -> Bool {
        do {
            return try removeRecordings(sparing: activeFolder)
        } catch {
            Log.history.error("HistoryStore: could not list recordings: \(error)")
            return false
        }
    }

    private static func removeRecordings(sparing activeFolder: URL?) throws -> Bool {
        let active = activeFolder?.resolvingSymlinksInPath()
        var removed = true
        for folder in try FileLayout.listSessionFolders(in: FileLayout.recordingsRoot)
        where folder.resolvingSymlinksInPath() != active {
            if !removeFolder(folder) { removed = false }
        }
        return removed
    }

    private static func removedRoot(beside recordings: URL) -> URL {
        recordings.deletingLastPathComponent().appendingPathComponent("removed", isDirectory: true)
    }

    // A rename takes the entire session out of recovery before the SQL commit.
    // If killed during recursive removal, launch finishes outside the scan root.
    private static func removeFolder(_ folder: URL) -> Bool {
        let files = FileManager.default
        let removed = removedRoot(beside: folder.deletingLastPathComponent())
        let destination = removed.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try files.createDirectory(at: removed, withIntermediateDirectories: true)
            try files.moveItem(at: folder, to: destination)
        } catch {
            if (error as? CocoaError)?.code == .fileNoSuchFile { return true }
            Log.history.error("HistoryStore: could not move deleted session: \(error)")
            return false
        }
        eraseRemoved(destination)
        return true
    }

    private static func eraseRemoved(_ folder: URL) {
        do {
            try FileManager.default.removeItem(at: folder)
        } catch {
            Log.history.error("HistoryStore: cleanup of deleted session failed: \(error)")
        }
    }

    public func reindex(recordingsRoot: URL = FileLayout.recordingsRoot) {
        for folder in FileLayout.sessionFolders(in: Self.removedRoot(beside: recordingsRoot))
        where UUID(uuidString: folder.lastPathComponent) != nil {
            Self.eraseRemoved(folder)
        }
        reindex(folders: FileLayout.sessionFolders(in: recordingsRoot))
    }

    func reindex(folders: some Sequence<URL>) {
        do {
            // GRDB 7.12.1 DatabaseWriter.write (checked 2026-12-25) serializes
            // the read with the save. Yield the writer between folders so a
            // key press never queues behind the entire walk.
            for folder in folders {
                try queue.write { db in
                    switch SessionMeta.readOrFail(from: folder) {
                    case .success(let meta):
                        // A pending stop in this run still owns the keep/discard decision.
                        if meta.runID == SessionMeta.currentRunID && meta.errorCode == "cancel_pending" { return }
                        try DictationRecord(meta: meta, folder: folder).save(db)
                    case .failure(let reason):
                        try salvage(folder: folder, reason: reason, db: db)?.save(db)
                    }
                }
            }
            try pruneMissingFolders()
            Self.notifyChanged()
        } catch {
            Log.history.error("HistoryStore: reindex failed: \(error)")
        }
    }

    // DatabaseQueue also serializes reads. Bound the time a hotkey waits
    // even when a whole library disappeared between launches.
    private func pruneMissingFolders() throws {
        var after = ""
        while true {
            let rows = try queue.read { db in
                try Row.fetchAll(db, sql: "SELECT id, folder FROM dictation WHERE id > ? ORDER BY id LIMIT 128",
                                 arguments: [after])
            }
            guard let last = rows.last else { return }
            after = last["id"]
            let missing = rows.filter { !FileManager.default.fileExists(atPath: $0["folder"]) }
            guard !missing.isEmpty else { continue }
            try queue.write { db in
                for row in missing {
                    let id: String = row["id"]
                    if let current = try DictationRecord.fetchOne(db, key: id),
                       !FileManager.default.fileExists(atPath: current.folder) {
                        try DictationRecord.deleteOne(db, key: id)
                    }
                }
            }
        }
    }

    /// A session folder whose meta.json is missing or will not decode, but
    /// which still holds audio.
    ///
    /// This used to be skipped silently, and that was the one hole in
    /// never-lose-words that nothing anywhere reported: with no readable meta
    /// the folder was invisible to History, to RecoveryScanner, to RetryQueue
    /// and to retention — a recording on disk that the app could neither show,
    /// transcribe, retry nor delete. The words are recoverable from the audio
    /// alone, so a minimal row is synthesized and written back; the user sees a
    /// failed dictation with a working Retry instead of nothing at all.
    private func salvage(folder: URL, reason: SessionMeta.ReadFailure, db: Database) throws -> DictationRecord? {
        guard reason.mayReplaceFile else {
            // The bytes are still on disk and may be the user's transcript.
            // Replacing them would be the data loss this method exists to
            // prevent, and synthesizing a row without writing would give the
            // session a derived id that the real meta.json does not share —
            // two rows for one recording once the file reads again. So: leave
            // it entirely, and say so, because the session stays invisible
            // until a later reindex finds it readable.
            Log.history.error("reindex: \(folder.lastPathComponent, privacy: .public) has a meta.json that could not be read (\(String(describing: reason), privacy: .public)) — left untouched, skipped this pass")
            return nil
        }
        let audio = FileLayout.audioCAF(in: folder)
        guard FileManager.default.fileExists(atPath: audio.path) else {
            // No meta and no audio: there is nothing here to lose. An empty
            // folder from an interrupted key-down, or something that was never
            // a session.
            if case .corrupt = reason {
                Log.history.error("reindex: \(folder.lastPathComponent, privacy: .public) has an undecodable meta.json and no audio — nothing to recover")
            }
            return nil
        }
        var meta = SessionMeta.salvaged(fromFolder: folder, audio: audio)
        // Keep the existing identity and any surviving words, never the old
        // queue membership (GRDB 7.12.1 fetchAll, checked 2026-12-27).
        let candidates = try DictationRecord.fetchAll(db, sql: "SELECT * FROM dictation WHERE folder LIKE ?",
                                                        arguments: ["%/" + folder.lastPathComponent])
        let canonical = folder.resolvingSymlinksInPath().path
        if let row = candidates.first(where: { $0.folderURL.resolvingSymlinksInPath().path == canonical }),
           let id = UUID(uuidString: row.id) {
            meta.id = id
            meta.rawTranscript = row.rawTranscript
            meta.cleanedTranscript = row.cleanedTranscript
            if row.isPartial { meta.errorCode = SessionMeta.partialTranscriptCode }
        }
        Log.history.error(
            "reindex: salvaging \(folder.lastPathComponent, privacy: .public) (meta \(String(describing: reason), privacy: .public)) as \(meta.id, privacy: .public) — audio kept, row retryable"
        )
        // Written back so the next reindex reads a real meta rather than
        // salvaging again. The indexed or folder-derived ID stays stable even
        // if the replacement fails.
        meta.write(to: folder)
        return DictationRecord(meta: meta, folder: folder)
    }

    // MARK: - Reads

    /// One row as it is now, whatever its status; nil when it is gone. Throws
    /// when the index can't be read, which is not the same answer as gone.
    public func record(id: String) throws -> DictationRecord? {
        try queue.read { db in try DictationRecord.fetchOne(db, key: id) }
    }

    public func records(matching query: String? = nil, limit: Int = 500) -> [DictationRecord] {
        // History is a library of words + things needing attention — never an
        // event log. Visible: anything with a transcript; retryable failures and
        // offline-queued items; long cancelled recordings (recoverable). Silent
        // rows and short cancels are discarded at the source and filtered here
        // for legacy data. In-flight statuses (recording/recorded/transcribing)
        // are NOT visible: the live session would surface in the attention shelf
        // with Retry/Discard controls that double-upload or destroy it mid-flight
        // (production pass 2); crash recovery reads them via interruptedRecords()
        // and normalizes every one at launch.
        let visible = """
            (rawTranscript IS NOT NULL OR cleanedTranscript IS NOT NULL
             OR status IN ('failed','queuedForRetry')
             OR (status = 'cancelled' AND (durationSeconds >= 10 OR errorCode = 'cancel_pending')))
            AND status != 'silent'
            """
        return (try? queue.read { db in
            if let query, !query.trimmingCharacters(in: .whitespaces).isEmpty {
                // Escape LIKE wildcards so "100%" finds "100%" (audit L28).
                let escaped = query
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "%", with: "\\%")
                    .replacingOccurrences(of: "_", with: "\\_")
                let pattern = "%\(escaped)%"
                return try DictationRecord
                    .filter(sql: "(rawTranscript LIKE ? ESCAPE '\\' OR cleanedTranscript LIKE ? ESCAPE '\\' OR targetAppName LIKE ? ESCAPE '\\') AND \(visible)",
                            arguments: [pattern, pattern, pattern])
                    .order(sql: "startedAt DESC")
                    .limit(limit)
                    .fetchAll(db)
            }
            return try DictationRecord
                .filter(sql: visible)
                .order(sql: "startedAt DESC")
                .limit(limit)
                .fetchAll(db)
        }) ?? []
    }

    /// Every row id, visibility filter bypassed — test-only observability.
    func allIDsForTesting() -> [String] {
        (try? queue.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM dictation ORDER BY startedAt")
        }) ?? []
    }

    /// Failure codes that clear on their own — every automatic drain retries them.
    public static let transientErrorCodes = ["network", "timeout", "rate_limit", "local_model"]

    /// Sessions the RetryQueue should drain: offline-queued rows plus failed
    /// rows whose errorCode is in `failedCodes` (the drain's trigger decides
    /// which walls may have lifted: a key change re-opens "auth", a model
    /// change "model").
    ///
    /// Older crash interruptions (queued, errorCode "recovered") are left out
    /// on purpose: RecoveryScanner marks them for a MANUAL Retry so a launch
    /// never silently uploads a pile of half-forgotten recordings.
    public func retryableRecords(failedCodes: [String] = HistoryStore.transientErrorCodes) -> [DictationRecord] {
        var sql = "(status = ? AND IFNULL(errorCode, '') != ?)"
        var arguments: [String] = [SessionMeta.Status.queuedForRetry.rawValue, "recovered"]
        if !failedCodes.isEmpty {
            sql += " OR (status = ? AND errorCode IN (\(failedCodes.map { _ in "?" }.joined(separator: ", "))))"
            arguments += [SessionMeta.Status.failed.rawValue] + failedCodes
        }
        return (try? queue.read { db in
            try DictationRecord
                .filter(sql: sql, arguments: StatementArguments(arguments))
                .order(sql: "startedAt ASC")
                .fetchAll(db)
        }) ?? []
    }

    /// Non-terminal sessions found at launch = the app died mid-flight.
    public func interruptedRecords() -> [DictationRecord] {
        (try? queue.read { db in
            try DictationRecord
                .filter(sql: "status IN (?, ?, ?)",
                        arguments: [SessionMeta.Status.recording.rawValue,
                                    SessionMeta.Status.recorded.rawValue,
                                    SessionMeta.Status.transcribing.rawValue])
                .order(sql: "startedAt DESC")
                .fetchAll(db)
        }) ?? []
    }

    public struct Stats: Equatable, Sendable {
        public var totalWords: Int
        public var totalDictations: Int
        public var averageWPM: Int

        public init(totalWords: Int, totalDictations: Int, averageWPM: Int) {
            self.totalWords = totalWords
            self.totalDictations = totalDictations
            self.averageWPM = averageWPM
        }
    }

    public func stats() -> Stats {
        (try? queue.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT cleanedTranscript, durationSeconds FROM dictation
                WHERE cleanedTranscript IS NOT NULL
                """)
            var words = 0
            var timedWords = 0
            var speech = 0.0
            for row in rows {
                let text: String = row["cleanedTranscript"] ?? ""
                // Whitespace-aware split (newlines count too — audit L29).
                let count = text.split(whereSeparator: \.isWhitespace).count
                words += count
                if let duration: Double = row["durationSeconds"], duration > 0 {
                    timedWords += count
                    speech += duration
                }
            }
            // WPM only over rows that actually have a duration.
            let wpm = speech > 10 ? Int(Double(timedWords) / (speech / 60)) : 0
            return Stats(totalWords: words, totalDictations: rows.count, averageWPM: wpm)
        }) ?? Stats(totalWords: 0, totalDictations: 0, averageWPM: 0)
    }
}
