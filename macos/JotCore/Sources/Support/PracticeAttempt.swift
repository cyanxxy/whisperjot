// Copyright 2026 Mansour Damanpak
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Observation

/// History's ISO date loses subsecond precision. Only a start observed
/// in this practice box can provide the identity of a usable receipt.
@MainActor
@Observable
public final class PracticeAttempt {
    public enum Update: Equatable {
        case landed(heard: String?, written: String, isPartial: Bool)
        case trouble(String, needsService: Bool = false)
    }

    private let appID: String?
    private let lookup: (String) throws -> DictationRecord?
    private var observing = false
    private var sessionID: UUID?
    public private(set) var pendingHint: UUID?

    public init(appID: String?, lookup: @escaping (String) throws -> DictationRecord?) {
        self.appID = appID
        self.lookup = lookup
    }

    public func reset() {
        observing = true
        sessionID = nil
        pendingHint = nil
    }

    public func leave() {
        observing = false
        sessionID = nil
        pendingHint = nil
    }

    public func started(id: UUID, target: String?) {
        guard observing, let appID, target == appID else { return }
        sessionID = id
        pendingHint = nil
    }

    private func receipt() -> DictationRecord? {
        guard observing, let sessionID else { return nil }
        do {
            guard let row = try lookup(sessionID.uuidString), row.id == sessionID.uuidString,
                  row.targetAppBundleID == appID else { return nil }
            return row
        } catch {
            Log.history.error("Couldn’t read the practice dictation: \(error)")
            return nil
        }
    }

    /// The field can change before or after History saves the insertion.
    /// No text needs to be retained here between those two notifications.
    public func update(field: String) -> Update? {
        guard let row = receipt() else { return nil }
        let status = SessionMeta.Status(rawValue: row.status)
        if status != .inserted { pendingHint = nil }
        switch status {
        case .inserted:
            guard let written = row.cleanedTranscript,
                  OnboardingPolicy.practiceMatches(target: row.targetAppBundleID, appID: appID,
                                                   transcript: written, field: field) else {
                pendingHint = sessionID
                return nil
            }
            let outcome = OnboardingPolicy.tryItOutcome(rawTranscript: row.rawTranscript, cleanedTranscript: written)
            leave()
            switch outcome {
            case .none: return nil
            case .celebrated: return .landed(heard: nil, written: written, isPartial: row.isPartial)
            case .reveal(let raw, let clean): return .landed(heard: raw, written: clean, isPartial: row.isPartial)
            }
        case .copiedToClipboard:
            return .trouble("Your words are on the clipboard. Click in the box and press ⌘V, or try again.")
        case .awaitingChip, .recovered:
            return .trouble("Your words are safe in History, but they couldn’t be typed here.")
        case .heldSecure:
            return .trouble("macOS is protecting a password field, so nothing was typed. Your words are in History.")
        case .queuedForRetry:
            return .trouble(row.errorCode == "offline"
                ? "You’re offline. The recording is saved and will be transcribed when you’re back."
                : "The recording is saved and will be transcribed later.")
        case .failed:
            switch row.errorCode {
            case "tooNoisy", "empty":
                return .trouble("No clear speech came through. Move closer to the microphone and try again.")
            case "auth", "model", "quota", "local_model":
                return .trouble("Your transcription service couldn’t do that one. The recording is in History.", needsService: true)
            default:
                return .trouble("That one didn’t get transcribed. The recording is in History. Try again.")
            }
        case .cancelled:
            return .trouble("Cancelled. The recording is in History.")
        case .recording, .recorded, .transcribing, .silent, .none:
            return nil
        }
    }

    public func stillUnplaced(_ id: UUID) -> Bool {
        pendingHint == id && sessionID == id && receipt()?.status == SessionMeta.Status.inserted.rawValue
    }
}
