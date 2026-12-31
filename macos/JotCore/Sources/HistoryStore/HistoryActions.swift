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

import Foundation

extension DictationRecord {
    var containsWords: Bool { rawTranscript != nil || cleanedTranscript != nil }

    /// Salvage may preserve words on a failed row. Those words belong in
    /// the timeline and must never be selected by Discard All.
    public var needsAttention: Bool {
        guard !containsWords else { return false }
        switch SessionMeta.Status(rawValue: status) {
        case .failed, .queuedForRetry, .cancelled: return true
        default: return false
        }
    }

    // Foundation resolvingSymlinksInPath, 2026-12-31. The same directory can
    // be enumerated as e.g. /private/var and originally indexed under /var.
    func belongs(to directory: URL) -> Bool {
        folder == directory.path || folderURL.resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path
    }

    func sameTranscript(as other: DictationRecord) -> Bool {
        id == other.id && belongs(to: other.folderURL) && rawTranscript == other.rawTranscript &&
            displayText == other.displayText && correctionID == other.correctionID
    }

    func sameAttentionRow(as other: DictationRecord) -> Bool {
        needsAttention && other.needsAttention && id == other.id && belongs(to: other.folderURL) &&
            status == other.status && errorCode == other.errorCode && errorMessage == other.errorMessage &&
            durationSeconds == other.durationSeconds
    }
}

extension SessionMeta {
    var containsWords: Bool { rawTranscript != nil || cleanedTranscript != nil }

    /// The caller has matched ID and folder. Only the file can authorize a
    /// request. The index can supply a missing answer and its delivery receipt.
    func restoringWords(from indexed: DictationRecord) -> SessionMeta {
        guard !containsWords, indexed.containsWords else { return self }
        var result = self
        result.rawTranscript = indexed.rawTranscript
        result.cleanedTranscript = indexed.cleanedTranscript
        result.correctionID = indexed.correctionID
        result.errorCode = indexed.errorCode
        if let receipt = Status(rawValue: indexed.status),
           [.inserted, .copiedToClipboard, .awaitingChip, .heldSecure, .recovered].contains(receipt) {
            result.status = receipt
            result.pipelineSeconds = indexed.pipelineSeconds
        }
        return result
    }
}

public enum HistoryCorrection: Equatable, Sendable {
    case saved(DictationRecord)
    case unchanged(DictationRecord)
    case conflict(DictationRecord)
    case unavailable
    case writeFailed
}

public struct HistoryDiscard: Sendable {
    public internal(set) var deleted = 0
    public internal(set) var skipped = 0
    public internal(set) var failed = 0
}

/// Keep the draft's original text separate from the version a user agrees
/// to replace. Both the pane and a Save can discover a new transcript.
public struct HistoryDraft: Sendable {
    public var text = ""
    public private(set) var latest: DictationRecord?
    private var base: DictationRecord?

    public init() {}

    public var editing: Bool { base != nil }

    public var conflict: DictationRecord? {
        guard let base, let latest, !base.sameTranscript(as: latest) else { return nil }
        return latest
    }

    public mutating func begin(on row: DictationRecord) {
        latest = row
        base = row
        text = row.displayText
    }

    public mutating func refresh(_ row: DictationRecord) {
        if let latest, latest.id != row.id || !latest.belongs(to: row.folderURL) { cancel() }
        latest = row
    }

    public mutating func cancel() {
        base = nil
        text = ""
    }

    public mutating func save(
        replacing confirmed: DictationRecord? = nil,
        using commit: (DictationRecord, String, String) -> HistoryCorrection
    ) {
        guard let base, let latest else { return }
        if let conflict {
            guard let confirmed, confirmed.sameTranscript(as: conflict) else { return }
        } else if confirmed != nil { return }
        let fixed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Even a seemingly identical answer may have changed again before
        // the pane refreshed. Only the store can call a draft unchanged.
        guard !fixed.isEmpty else {
            cancel()
            return
        }
        switch commit(latest, base.displayText, fixed) {
        case .saved(let row), .unchanged(let row):
            self.latest = row
            cancel()
        case .conflict(let row):
            self.latest = row
        case .unavailable, .writeFailed:
            break
        }
    }
}
