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

/// Per-dictation metadata, persisted as meta.json in the session folder.
/// Written at every status transition so crash recovery (M6 RecoveryScanner) can
/// tell exactly how far a session got. Terminal-status writes are the source of
/// truth for "was anything lost?"
public struct SessionMeta: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case recording
        /// Audio finalized on disk; transcription not yet complete.
        case recorded
        case transcribing
        case inserted
        case copiedToClipboard
        case awaitingChip
        case heldSecure
        case queuedForRetry
        /// Transcribed after a crash/offline drain — the text was NEVER put on
        /// the clipboard, so no UI may promise "Ready to paste".
        case recovered
        case silent
        case cancelled
        case failed
    }

    /// The `errorCode` of a row that has its words, but perhaps not all of
    /// them: the model stopped before the end of the audio. The status still
    /// says where the text went.
    public static let partialTranscriptCode = "partial"

    /// Whether words may be missing from the transcript.
    public var isPartial: Bool { rawTranscript != nil && errorCode == Self.partialTranscriptCode }

    // A compatible reader can display newer metadata but writing it back
    // with an older schema would erase fields this build does not know.
    var supportsUpdates: Bool { (schemaVersion ?? 1) <= Self.currentSchemaVersion }

    var isInFlight: Bool { status == .recording || status == .recorded || status == .transcribing }

    var isDiscarded: Bool { supportsUpdates && status == .silent && errorCode == "discarded" }

    /// Whether a background retry may send this recording to `current`. The
    /// audio was meant for one service: switching to another, or from one that
    /// runs on this Mac, does not hand it the recordings still waiting.
    func mayGo(to context: DictationContext) -> Bool {
        guard let current = context.provider, provider == nil || provider == current.rawValue else { return false }
        if let requestedModel, requestedModel != context.requestedModel { return false }
        if let requestedRevision, requestedRevision != context.requestedRevision { return false }
        if let endpointID, endpointID != context.endpointID { return false }
        return true
    }

    var requiresManualRetry: Bool {
        status == .cancelled || errorCode == RecoveryTriage.recoveredCode ||
            errorCode == "meta_unreadable" || errorCode == "manual_retry" || errorCode == "no_speech"
    }

    mutating func bind(to context: DictationContext) {
        provider = context.provider?.rawValue
        requestedModel = context.requestedModel
        requestedRevision = context.requestedRevision
        endpointID = context.endpointID
    }

    public func matchesSelection(_ provider: SettingsStore.TranscriptionProvider) -> Bool {
        var context = DictationContext()
        context.select(provider)
        return mayGo(to: context)
    }

    var dictationContext: DictationContext {
        DictationContext(targetAppBundleID: targetAppBundleID, targetAppName: targetAppName)
    }

    /// Applies a background transcription result (retry or crash recovery) —
    /// `.recovered`, never `.awaitingChip` (text was never placed on the
    /// clipboard), clearing any stale error fields.
    mutating func applyRecovered(_ result: TranscriptionResult) {
        rawTranscript = result.rawTranscript
        cleanedTranscript = result.cleanedTranscript
        modelID = result.modelID
        status = .recovered
        retryNotBefore = nil
        errorCode = result.isPartial ? Self.partialTranscriptCode : nil
        errorMessage = nil
    }

    /// What the shape of this file is. Optional (like every field added after
    /// v1) so meta.json written by older builds still decodes, and read back
    /// as `1` when absent.
    ///
    /// It exists so a file this build cannot understand can be told apart from
    /// a file that is corrupt — and, above all, from a file that is ABSENT.
    /// Those three used to be one case: `read` returned nil for all of them and
    /// every caller treated nil as "this session does not exist".
    public var schemaVersion: Int?
    // Wall time can jump backwards, and ISO-8601 drops fractional seconds.
    static let currentRunID = UUID()
    public var runID: UUID?
    public var requiresRecoveryPermit: Bool?

    // Pre-create this file so Esc can revoke automatic recovery even when the
    // folder refuses atomic replacements (Foundation Data.write, 2026-12-27).
    static func setRecoveryPermit(_ permitted: Bool, in folder: URL) {
        do {
            try Data(permitted ? [1] : []).write(to: folder.appendingPathComponent("auto-recover"))
        } catch {
            Log.history.error("Could not update automatic recovery permission: \(error)")
        }
    }

    public var id: UUID
    public var startedAt: Date
    public var status: Status
    public var targetAppBundleID: String?
    public var targetAppName: String?
    public var audioDurationSeconds: Double?
    /// Device-change gap markers: seconds-from-start where audio may have a seam.
    public var gapMarkers: [Double]
    public var rawTranscript: String?
    public var cleanedTranscript: String?
    /// A later edit can restore the same text while a retry is running.
    var correctionID: UUID?
    public var errorCode: String?
    /// Human-relevant API error detail (e.g. the 404 body naming the model).
    public var errorMessage: String?
    public var modelID: String?
    /// The service this recording was made for
    /// (`SettingsStore.TranscriptionProvider`). A retry nobody asked for goes
    /// to that one only. Nil in files written before it was recorded.
    public var provider: String?
    /// The requested target exists before the first successful result. Missing
    /// on legacy rows, which retain their original provider-only rule.
    public var requestedModel: String?
    var requestedRevision: String?
    var endpointID: String?
    // The existing ISO date encoder drops fractions. Preserve subsecond
    // eligibility at the boundary, even across a restart.
    private var retryNotBeforeReferenceSeconds: TimeInterval?
    public var retryNotBefore: Date? {
        get { retryNotBeforeReferenceSeconds.map(Date.init(timeIntervalSinceReferenceDate:)) }
        set { retryNotBeforeReferenceSeconds = newValue?.timeIntervalSinceReferenceDate }
    }
    /// Key-up → terminal-state latency, for the local stats overlay.
    public var pipelineSeconds: Double?
    /// How loud the room was (10th-percentile level, dBFS) and how loud the
    /// speech got. Recorded on EVERY session regardless of settings: these are
    /// the numbers that let the noise thresholds be calibrated from real
    /// dictations instead of guessed, and they make a History row diagnostic
    /// ("it was −38 dB in there") rather than merely descriptive.
    /// Optional, so meta.json written by older builds still decodes.
    public var noiseFloorDBFS: Double?
    public var speechPeakDBFS: Double?
    /// Automatic-retry bookkeeping (RetryQueue): how many drains have tried
    /// this row and failed transiently, and when. Bounds the queue's promise —
    /// a row that can never succeed must not be re-sent forever — and lets a
    /// daily-quota row wait for the next quota day. Optional, so meta.json
    /// written by older builds still decodes.
    public var retryAttempts: Int?
    public var firstRetryAt: Date?
    public var lastRetryAt: Date?

    /// The shape this build writes.
    public static let currentSchemaVersion = 1

    public init(id: UUID, startedAt: Date, status: Status) {
        self.schemaVersion = Self.currentSchemaVersion
        self.id = id
        self.startedAt = startedAt
        self.status = status
        self.gapMarkers = []
    }

    // MARK: - Disk I/O (atomic)

    @discardableResult
    public func write(to folder: URL) -> Bool {
        let url = FileLayout.metaJSON(in: folder)
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(self)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            Log.history.error("SessionMeta: write failed for \(self.id, privacy: .public): \(error)")
            return false
        }
    }

    /// Why `read` came back empty. The distinction matters: a folder with no
    /// meta at all but audio on disk still holds the user's words, and used to
    /// be indistinguishable from a folder that was never a session.
    public enum ReadFailure: Error, Equatable, Sendable {
        /// There is no meta.json in the folder.
        case missing
        /// A meta.json is there and does not decode.
        case corrupt(String)
        /// A meta.json is there and could not be READ. Its bytes may be
        /// perfectly good, so nothing may replace it on the strength of this.
        case unreadable(String)
        /// A meta.json a newer build wrote that this one cannot decode: a
        /// schema version above this build's, or a status it has no name for.
        /// It is not damage, and
        /// replacing it with a salvaged row would throw away what that build
        /// saved, the words included.
        case unrecognized(String)

        /// Whether salvage may write over what is on disk. A file that is
        /// absent, or that nothing can decode, loses nothing by being replaced
        /// — but a file we merely failed to READ may hold the user's
        /// transcript, and replacing it on a transient error would destroy the
        /// very words salvage exists to save.
        public var mayReplaceFile: Bool {
            switch self {
            case .missing, .corrupt: return true
            case .unreadable, .unrecognized: return false
            }
        }
    }

    public static func read(from folder: URL) -> SessionMeta? {
        try? readOrFail(from: folder).get()
    }

    /// `read`, but saying what went wrong — and SAYING it: a decode failure
    /// used to be swallowed by `try?` with no log at any level, so a session
    /// that had become invisible to History, crash recovery, retry and
    /// retention left no trace of having done so.
    public static func readOrFail(from folder: URL) -> Result<SessionMeta, ReadFailure> {
        let url = FileLayout.metaJSON(in: folder)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            // "No such file" is the ordinary case and means there is nothing
            // on disk to lose. Every OTHER read error — a lock, a permission,
            // a file on an iCloud or network volume that has not materialised
            // — leaves bytes there that may be the user's transcript, so it
            // must never be reported as absence: salvage replaces what is
            // absent, and replacing those bytes would destroy them.
            let nsError = error as NSError
            let absent = nsError.domain == NSCocoaErrorDomain
                && (nsError.code == NSFileNoSuchFileError || nsError.code == NSFileReadNoSuchFileError)
            if absent { return .failure(.missing) }
            Log.history.error(
                "SessionMeta: meta.json at \(folder.lastPathComponent, privacy: .public) could not be read (\(String(describing: error), privacy: .public))"
            )
            return .failure(.unreadable(String(describing: error)))
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            // A newer file that still decodes is read as far as this build's
            // fields go, so its session stays visible.
            var meta = try decoder.decode(SessionMeta.self, from: data)
            if meta.requiresRecoveryPermit == true,
               [.recording, .recorded, .transcribing].contains(meta.status),
               (try? Data(contentsOf: folder.appendingPathComponent("auto-recover"))) != Data([1]) {
                meta.status = .cancelled
                meta.errorCode = "cancel_pending"
            }
            return .success(meta)
        } catch {
            if let reason = newerShape(data) {
                return .failure(unrecognized(reason, in: folder))
            }
            Log.history.error(
                "SessionMeta: meta.json at \(folder.lastPathComponent, privacy: .public) will not decode (\(String(describing: error), privacy: .public)) — \(data.count) bytes"
            )
            return .failure(.corrupt(String(describing: error)))
        }
    }

    private static func unrecognized(_ reason: String, in folder: URL) -> ReadFailure {
        Log.history.error(
            "SessionMeta: meta.json at \(folder.lastPathComponent, privacy: .public) is from a newer build (\(reason, privacy: .public)) — left as it is"
        )
        return .unrecognized(reason)
    }

    /// Why bytes that will not decode are a file from a newer build rather
    /// than damage, or nil when they are damage: a JSON object with a schema
    /// version above this build's, or a status this build has no name for.
    static func newerShape(_ data: Data) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let version = object["schemaVersion"] as? Int, version > currentSchemaVersion {
            return "schema version \(version)"
        }
        if let status = object["status"] as? String, Status(rawValue: status) == nil {
            return "unknown status"
        }
        return nil
    }

    /// A minimal meta for a session folder whose own meta.json is gone or
    /// unreadable, so the audio inside it becomes a visible, retryable History
    /// row instead of a file nothing in the app can see.
    ///
    /// The id is derived from the folder name rather than minted fresh: salvage
    /// runs on every reindex, and a random id would add a duplicate row each
    /// time if the repair write also failed. `startedAt` comes from the
    /// timestamp-prefixed folder name, falling back to the audio file's
    /// creation date.
    public static func salvaged(fromFolder folder: URL, audio: URL) -> SessionMeta {
        var meta = SessionMeta(
            id: derivedID(forFolderNamed: folder.lastPathComponent),
            startedAt: startDate(forFolderNamed: folder.lastPathComponent)
                ?? creationDate(of: audio)
                ?? Date(),
            // Permanent until the user acts, and deliberately not a code the
            // automatic drain picks up: nothing is known about this recording,
            // so uploading it unasked is exactly the surprise RecoveryScanner
            // avoids for older interruptions.
            status: .failed
        )
        meta.errorCode = "meta_unreadable"
        meta.errorMessage = "The details of this dictation were lost, but the audio is here — Retry to transcribe it."
        meta.audioDurationSeconds = FileLayout.estimatedDuration(ofCAF: audio)
        return meta
    }

    /// Stable id for a folder name, so repeated salvage of the same folder
    /// yields the same row.
    static func derivedID(forFolderNamed name: String) -> UUID {
        var digest = SHA256()
        digest.update(data: Data("jot-salvaged-session".utf8))
        digest.update(data: Data(name.utf8))
        var bytes = Array(digest.finalize().prefix(16))
        // Present it as a v4-shaped UUID so nothing downstream has to care
        // where it came from.
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    /// Session folders are named `yyyyMMdd-HHmmss-<first 8 of the id>`.
    static func startDate(forFolderNamed name: String) -> Date? {
        let parts = name.split(separator: "-")
        guard parts.count >= 2 else { return nil }
        return FileLayout.sessionDateFormatter().date(from: "\(parts[0])-\(parts[1])")
    }

    static func creationDate(of url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.creationDate] as? Date
    }
}
