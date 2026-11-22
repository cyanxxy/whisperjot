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

public extension Notification.Name {
    /// Posted after learning evidence (including the declined/undone list)
    /// changes, so DictionaryView can keep its skipped-words list current.
    static let jotLearningDidChange = Notification.Name("com.ammaar.jot.learning-changed")
}

/// Corrections seen but not yet learned, plus terms the user has undone.
///
/// Persisted because the spelling rule needs TWO sightings and those can be
/// days apart. Holds only the corrected words themselves — never the text
/// around them — and never leaves the Mac.
public struct LearningEvidence: Codable, Equatable, Sendable {
    public struct Pending: Codable, Equatable, Sendable {
        public var correction: LearnedCorrection
        public var count: Int
        public var lastSeen: Date
    }

    /// Bounded so a long-lived install can't grow it without limit.
    public static let maxPending = 200
    /// A one-off from a month ago is not repeated evidence.
    public static let maxAge: TimeInterval = 30 * 86_400
    public static let maxDeclined = 200

    public private(set) var pending: [Pending] = []
    /// Case-folded terms the user undid; never relearned.
    public private(set) var declined: [String] = []

    public init() {}

    public func isDeclined(_ term: String) -> Bool {
        declined.contains(term.lowercased())
    }

    /// Forget every pending sighting of `term` and never learn it again.
    public mutating func decline(term: String) {
        let folded = term.lowercased()
        pending.removeAll { $0.correction.right.lowercased() == folded }
        declined.removeAll { $0 == folded }
        declined.append(folded)
        if declined.count > Self.maxDeclined {
            declined.removeFirst(declined.count - Self.maxDeclined)
        }
    }

    /// Re-allow a previously undone term so auto-learn can learn it again.
    public mutating func allow(term: String) {
        let folded = term.lowercased()
        declined.removeAll { $0 == folded }
    }

    /// Re-allow all previously undone terms.
    public mutating func allowAll() {
        declined.removeAll()
    }

    mutating func bump(_ correction: LearnedCorrection, now: Date) -> Int {
        if let index = pending.firstIndex(where: { $0.correction.evidenceKey == correction.evidenceKey }) {
            pending[index].count += 1
            pending[index].lastSeen = now
            return pending[index].count
        }
        pending.append(Pending(correction: correction, count: 1, lastSeen: now))
        return 1
    }

    mutating func clear(_ correction: LearnedCorrection) {
        pending.removeAll { $0.correction.evidenceKey == correction.evidenceKey }
    }

    mutating func expire(now: Date) {
        pending.removeAll { now.timeIntervalSince($0.lastSeen) > Self.maxAge }
    }

    mutating func cap() {
        guard pending.count > Self.maxPending else { return }
        pending.sort { $0.lastSeen < $1.lastSeen }
        pending.removeFirst(pending.count - Self.maxPending)
    }
}

/// UserDefaults persistence for `LearningEvidence`, next to the dictionary it
/// feeds. Injected defaults so tests never touch the user's real evidence.
public struct LearningStore: @unchecked Sendable {
    private static let key = "learningEvidence"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> LearningEvidence {
        guard let data = defaults.data(forKey: Self.key),
              let evidence = try? JSONDecoder().decode(LearningEvidence.self, from: data) else {
            return LearningEvidence()
        }
        return evidence
    }

    public func save(_ evidence: LearningEvidence) {
        if let data = try? JSONEncoder().encode(evidence) {
            defaults.set(data, forKey: Self.key)
            NotificationCenter.default.post(name: .jotLearningDidChange, object: nil)
        }
    }

    /// Accumulate and persist in one step; returns what crossed its threshold.
    @discardableResult
    public func record(_ corrections: [LearnedCorrection], now: Date = Date()) -> [LearnedCorrection] {
        guard !corrections.isEmpty else { return [] }
        var evidence = load()
        let learned = EditLearner.accumulate(corrections, into: &evidence, now: now)
        save(evidence)
        return learned
    }

    /// A fix made in History: accepted at once, never against an undo.
    public func recordExplicit(_ corrections: [LearnedCorrection]) -> [LearnedCorrection] {
        guard !corrections.isEmpty else { return [] }
        var evidence = load()
        let accepted = EditLearner.acceptExplicit(corrections, into: &evidence)
        save(evidence)
        return accepted
    }

    public func decline(term: String) {
        var evidence = load()
        evidence.decline(term: term)
        save(evidence)
    }

    /// Remove `term` from the never-learn-again list so edits can teach it again.
    public func allow(term: String) {
        var evidence = load()
        guard evidence.isDeclined(term) else { return }
        evidence.allow(term: term)
        save(evidence)
    }

    /// Clear the entire never-learn-again list while keeping pending sightings.
    public func allowAll() {
        var evidence = load()
        guard !evidence.declined.isEmpty else { return }
        evidence.allowAll()
        save(evidence)
    }

    /// Wipes pending evidence and the undo list (Delete all history).
    public func reset() {
        defaults.removeObject(forKey: Self.key)
        NotificationCenter.default.post(name: .jotLearningDidChange, object: nil)
    }
}
