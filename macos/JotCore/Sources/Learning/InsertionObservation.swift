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

import ApplicationServices
import Foundation

/// An AXUIElement that can cross into the read-back's background task. AX
/// elements are immutable handles to another process's object; the AX API
/// itself is safe to call off the main thread.
public struct AXElementRef: @unchecked Sendable {
    public let element: AXUIElement

    public init(_ element: AXUIElement) {
        self.element = element
    }
}

/// Where a dictation landed, captured right after a successful insertion so
/// the field can be re-read later (§4.3). Holds the inserted text and up to
/// `EditLearner.contextRadius` characters before it — nothing else from the
/// field — in memory only, never persisted.
public struct InsertionObservation: Identifiable, Sendable {
    public let id: UUID
    public let pid: pid_t
    public let bundleID: String?
    /// nil only in tests; the real capture always has one.
    public let element: AXElementRef?
    public let inserted: String
    /// UTF-16 offset of the inserted text's first character in the field.
    public let location: Int
    /// The field's text immediately before `location` at insertion time —
    /// what EditLearner locates the window by.
    public let contextBefore: String
    public let insertedAt: Date

    public init(
        id: UUID = UUID(),
        pid: pid_t,
        bundleID: String?,
        element: AXElementRef?,
        inserted: String,
        location: Int,
        contextBefore: String,
        insertedAt: Date = Date()
    ) {
        self.id = id
        self.pid = pid
        self.bundleID = bundleID
        self.element = element
        self.inserted = inserted
        self.location = location
        self.contextBefore = contextBefore
        self.insertedAt = insertedAt
    }

    /// The window to re-read: from the start of the context through the
    /// inserted text plus `radius` characters of whatever follows.
    public func readRange(radius: Int = EditLearner.contextRadius) -> NSRange {
        let start = location - contextBefore.utf16.count
        return NSRange(location: start, length: contextBefore.utf16.count + inserted.utf16.count + radius)
    }
}

/// What the re-read found.
public struct ObservedWindow: Equatable, Sendable {
    /// The field's text from `readRange().location`.
    public var text: String
    /// The read stopped before the end of the field.
    public var isClipped: Bool

    public init(text: String, isClipped: Bool) {
        self.text = text
        self.isClipped = isClipped
    }
}

/// Why a capture could not pin the insertion down. Logged, so "it never
/// learns in app X" has an answer without attaching a debugger.
public enum CaptureMiss: String, Error, Sendable {
    case secureInput
    case noFocusedElement
    case otherApp
    case notTextElement
    case noCursor
    case selection
    case cursorBeforeText
    case unreadable
    case textNotAtCursor
}

/// The AX seam: AXReadBack in the app, a stub in tests.
public protocol EditReading: Sendable {
    /// Captures where `inserted` just landed, or why it can't be pinned down
    /// exactly (no range support, secure field, different app, the text isn't
    /// where the cursor says it should be yet).
    func capture(inserted: String, expectedPID: pid_t?, bundleID: String?) async -> Result<InsertionObservation, CaptureMiss>
    /// Re-reads the scoped window, or nil when it must not or cannot be read.
    func read(_ observation: InsertionObservation) async -> ObservedWindow?
    /// Whether the system-wide focus is on the observed element right now.
    func isFocused(_ observation: InsertionObservation) async -> Bool
}
