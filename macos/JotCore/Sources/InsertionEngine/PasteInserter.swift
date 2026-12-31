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

import AppKit
import Carbon.HIToolbox
import Foundation
import Sauce

/// The slice of NSPasteboard the paste tier touches, so the snapshot/restore
/// bookkeeping can be exercised headlessly with a fake.
@MainActor
protocol PasteboardStore: AnyObject {
    var changeCount: Int { get }
    /// Every item, every type, as raw data.
    func readItems() -> [PasteInserter.ItemData]
    /// clearContents + write; an empty array leaves the pasteboard empty.
    @discardableResult
    func replaceContents(with items: [PasteInserter.ItemData], ifUnchangedSince expected: Int?,
                         restoringOnFailure snapshot: [PasteInserter.ItemData]) -> Bool
    /// clearContents + one item whose `.string` is a promise: `text` is handed
    /// over only when some process asks for it, and `onRead` fires then. Once,
    /// at most — the pasteboard keeps the answer, so later readers are silent.
    /// Nil if writing failed. False when the text had to be written outright instead: it is on the
    /// pasteboard all the same, and `onRead` will never fire.
    func replaceContents(with item: PasteInserter.ItemData, promising text: String,
                         restoringOnFailure snapshot: [PasteInserter.ItemData], onRead: @escaping @MainActor () -> Void) -> Bool?
}

extension PasteboardStore {
    @discardableResult
    func replaceContents(with items: [PasteInserter.ItemData], ifUnchangedSince expected: Int? = nil) -> Bool {
        replaceContents(with: items, ifUnchangedSince: expected, restoringOnFailure: [])
    }
}

@MainActor
final class SystemPasteboard: PasteboardStore {
    private let pasteboard: NSPasteboard
    /// The promise on the pasteboard, if the last write left one. Held here
    /// because nothing documents that the pasteboard item keeps its provider
    /// alive, and a promise with no provider pastes nothing.
    private var promise: PromisedText?

    init(_ pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    var changeCount: Int { pasteboard.changeCount }

    func readItems() -> [PasteInserter.ItemData] {
        (pasteboard.pasteboardItems ?? []).map { item in
            // Never read the payload of our own transcript (asking for `.string`
            // would keep our own promise) or of concealed/transient items: their
            // marker types often carry nil data (declared via `declareTypes` /
            // `setData(nil, forType:)`), and reading `.string` would copy secret
            // bytes into memory or fulfill a password manager's promise.
            if let marker = PasteInserter.nonRestorableTypes.first(where: { item.types.contains($0) }) {
                return [marker: marker == PasteInserter.sessionMarker ? item.data(forType: marker) ?? Data() : Data()]
            }
            var entry: PasteInserter.ItemData = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    entry[type] = data
                }
            }
            return entry
        }
    }

    @discardableResult
    func replaceContents(with items: [PasteInserter.ItemData], ifUnchangedSince expected: Int?,
                         restoringOnFailure snapshot: [PasteInserter.ItemData]) -> Bool {
        // AppKit NSPasteboard.changeCount / clearContents (2026-12-25)
        // are separate operations. Another process can still copy between them.
        var prepared: [NSPasteboardItem] = []
        for entry in items {
            let item = NSPasteboardItem()
            for (type, data) in entry {
                guard item.setData(data, forType: type) else { return false }
            }
            prepared.append(item)
        }
        return commit(prepared, ifUnchangedSince: expected, promise: nil, restoringOnFailure: snapshot)
    }

    func replaceContents(with item: PasteInserter.ItemData, promising text: String,
                         restoringOnFailure snapshot: [PasteInserter.ItemData], onRead: @escaping @MainActor () -> Void) -> Bool? {
        let expected = pasteboard.changeCount
        let promise = PromisedText(text, onRead: onRead)
        let promised = NSPasteboardItem()
        for (type, data) in item {
            guard promised.setData(data, forType: type) else { return nil }
        }
        let isPromise = promised.setDataProvider(promise, forTypes: [.string])
        if !isPromise {
            // Never a clipboard with our marker and no words.
            Log.insertion.error("the pasteboard refused the promise — writing the text outright")
            guard promised.setString(text, forType: .string) else { return nil }
        }
        guard commit([promised], ifUnchangedSince: expected, promise: isPromise ? promise : nil,
                     restoringOnFailure: snapshot) else { return nil }
        return isPromise
    }

    private func commit(_ prepared: [NSPasteboardItem], ifUnchangedSince expected: Int?,
                        promise: PromisedText?, restoringOnFailure snapshot: [PasteInserter.ItemData]) -> Bool {
        if let expected, pasteboard.changeCount != expected { return false }
        let cleared = pasteboard.clearContents()
        self.promise = promise
        if prepared.isEmpty || pasteboard.writeObjects(prepared) { return true }
        self.promise = nil
        // AppKit changeCount and writeObjects (2026-12-30). A failed write
        // can leave an empty board, or another app may already own it.
        if !snapshot.isEmpty, pasteboard.changeCount == cleared,
           !replaceContents(with: snapshot, ifUnchangedSince: cleared, restoringOnFailure: []) {
            Log.insertion.error("Couldn’t restore the clipboard after a refused write")
        }
        return false
    }
}

/// The transcript, kept back until a process asks the pasteboard for it.
///
/// `NSPasteboardItemDataProvider` (AppKit reference, read 2026-11-20) is
/// "messaged to provide the data for any of the specified types when
/// requested", and is finished with once it "has fulfilled all promises, or
/// because ownership of the pasteboard has changed". Measured on macOS 27.2
/// with a second process as the reader: the first request for the string
/// calls this on the main thread, a second request does not (the pasteboard
/// answers it from what it was given), asking for the item's types or for a
/// type written outright calls nothing, and none of it moves `changeCount`.
private final class PromisedText: NSObject, NSPasteboardItemDataProvider {
    private let text: String
    private let onRead: @MainActor () -> Void

    init(_ text: String, onRead: @escaping @MainActor () -> Void) {
        self.text = text
        self.onRead = onRead
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        item.setString(text, forType: type)
        let onRead = onRead
        // The main thread is where this was measured to arrive, not where
        // anything documents it must: asserting it would turn a change in
        // AppKit into a crash in the middle of a paste.
        if Thread.isMainThread {
            MainActor.assumeIsolated { onRead() }
        } else {
            Task { @MainActor in onRead() }
        }
    }
}

/// Tier 2: pasteboard + synthesized ⌘V — the universal method.
///
/// Hardening (research: every shipping app's bug list):
///  - Snapshot ALL pasteboard item types and restore only if our write is still
///    current (changeCount + session-UUID marker type) — a user copy mid-flight wins.
///  - Transient/AutoGenerated marker types so clipboard managers skip the write.
///  - Layout-correct 'V' keycode via Sauce ('v' is 9 on QWERTY, 47 on Dvorak).
///  - Synthetic events tagged with SyntheticEventTag so our own tap ignores them.
///  - Restore delay ~1s (critic reconciliation #4) — slow apps read the pasteboard
///    late; a too-early restore pastes the user's OLD clipboard.
///
/// With "Check that pasted text was taken" on, the transcript goes on the
/// clipboard as a promise instead, and the paste waits to see it read. The
/// idea is Handy's "reliable paste" (`cjpais/Handy`, `paste_tx`, MIT); what is
/// done with it here is different, because of what a promise can and cannot
/// say. It is kept once, by whoever asks first, so a read means *someone* took
/// the text — the app, or a clipboard manager that ignores the transient
/// markers. That is not proof enough to hand the clipboard back any sooner
/// than the fixed delay does, so a read never shortens the wait: it can only
/// lengthen it, for an app that read late. What a promise does say for
/// certain is the opposite case. Nothing read it: the ⌘V was posted and no
/// app took the words — the case that used to be reported as inserted, a
/// second before the restore took the transcript off the clipboard too.
@MainActor
public final class PasteInserter {
    public typealias ItemData = [NSPasteboard.PasteboardType: Data]

    /// What became of one paste.
    public enum Result: Equatable, Sendable {
        /// ⌘V was posted. Whether the app took the text is not known.
        case posted
        /// ⌘V was posted and the clipboard was then read.
        case read
        /// ⌘V was posted and nothing read the clipboard: no app took the text,
        /// which is now on the clipboard outright, for the user's own ⌘V. The
        /// user's clipboard is not lost: the next paste restores it.
        case unread
        /// ⌘V could not be posted. The text is on the clipboard.
        case notPosted
        /// The clipboard changed or refused the write. Leave it alone.
        case interrupted
    }

    public static let restoreDelay: TimeInterval = 1.0
    /// How long the transcript stays after it was read. An app can come back
    /// for it — Chromium probes the clipboard and then reads it — and only the
    /// first request is ever seen. 200 ms is Handy's figure for that
    /// (`QUIET_PERIOD`), carried over on their evidence, not ours.
    public nonisolated static let readGrace: TimeInterval = 0.2
    static let sessionMarker = NSPasteboard.PasteboardType("com.ammaar.jot.transient")
    static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    static let nonRestorableTypes: [NSPasteboard.PasteboardType] = [sessionMarker, concealedType, transientType]
    private static let autoGeneratedType = NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")

    /// ONE paster per process. The pending restore below is the only copy of
    /// the user's real clipboard while a transcript sits on it; a second
    /// instance (the menu's "Paste last transcript" used to build its own)
    /// can't see it, re-snapshots our transcript, and wipes the clipboard.
    public static let shared = PasteInserter()

    private let pasteboard: PasteboardStore
    private let delay: TimeInterval
    private let grace: TimeInterval
    private let waitsForRead: @MainActor () -> Bool
    private let postKeystroke: @MainActor () async -> Bool

    public convenience init() {
        self.init(
            pasteboard: SystemPasteboard(), restoreDelay: Self.restoreDelay,
            // A Return after the paste needs to know the paste was taken.
            waitsForRead: {
                let settings = SettingsStore()
                return settings.pasteWaitsForRead || settings.submitsAfterInsert
            },
            postKeystroke: Self.postCmdV
        )
    }

    init(
        pasteboard: PasteboardStore,
        restoreDelay: TimeInterval,
        readGrace: TimeInterval = PasteInserter.readGrace,
        waitsForRead: @escaping @MainActor () -> Bool = { false },
        postKeystroke: @escaping @MainActor () async -> Bool
    ) {
        self.pasteboard = pasteboard
        self.delay = restoreDelay
        self.grace = readGrace
        self.waitsForRead = waitsForRead
        self.postKeystroke = postKeystroke
    }

    /// The user's clipboard as it was before our FIRST unrestored write, and
    /// the changeCount our latest write produced. Survives a back-to-back
    /// paste: the second one carries it forward instead of snapshotting our
    /// own transcript (which the marker filter drops, leaving nothing to
    /// restore — two dictations within ~1s used to EMPTY the clipboard).
    private struct PendingRestore {
        let snapshot: [ItemData]
        let changeCount: Int
        let marker: Data
    }
    private var pending: PendingRestore?
    private(set) var restoreTask: Task<Void, Never>?
    /// The paste still waiting to see its promise read, if there is one.
    private var awaitedRead: ReadWait?

    /// `.posted` means the ⌘V events were POSTED. There is no OS-level receipt
    /// that the frontmost app performed the paste (audit #12) — this is the
    /// industry floor; the transcript always remains recoverable from History
    /// and stays on the clipboard until restore.
    ///
    /// Returns RIGHT AFTER ⌘V posts — the ~1s clipboard restore runs in a
    /// background task so the session isn't pinned in .inserting for a second
    /// after the text visibly landed (production pass 2, P0: the next dictation's
    /// begin was silently rejected in that window). Waiting for the read keeps
    /// that promise where it matters: it returns the moment the clipboard is
    /// read, and spends the delay only on a paste that nothing took.
    public func paste(_ text: String, canContinue: @MainActor () -> Bool = { true }) async -> Result {
        guard !Task.isCancelled else { return .interrupted }
        cancelPendingWork()
        let expected = pasteboard.changeCount
        let snapshot = userClipboard(at: expected)
        guard canContinue() else {
            restoreNow()
            return .interrupted
        }
        pending = nil

        var item: ItemData = [:]
        let marker = Data(UUID().uuidString.utf8)
        item[Self.sessionMarker] = marker
        item[Self.transientType] = Data()
        item[Self.autoGeneratedType] = Data()
        if waitsForRead() {
            guard pasteboard.changeCount == expected else { return .interrupted }
            return await pasteAwaitingRead(text, markers: item, snapshot: snapshot, canContinue: canContinue)
        }
        item[.string] = Data(text.utf8)
        guard pasteboard.replaceContents(with: [item], ifUnchangedSince: expected, restoringOnFailure: snapshot),
              let ourChangeCount = ownedRevision(item) else { return .interrupted }

        // No settle sleep: writeObjects commits synchronously (changeCount has
        // already advanced above) and ⌘V is posted only after, so no reader can
        // observe the old pasteboard. The 100ms here was pure latency between
        // the transcript existing and the user seeing it.
        // Publish before posting suspends. A second paste or quit must be
        // able to recover the original, even if this post returns last.
        pending = PendingRestore(snapshot: snapshot, changeCount: ourChangeCount, marker: marker)
        guard canContinue() else { return interrupt(ourChangeCount) }
        guard await postKeystroke() else {
            return failedPost(text, revision: ourChangeCount, canContinue: canContinue)
        }
        guard pending?.changeCount == ourChangeCount else { return .posted }

        // ~1s (critic reconciliation #4): slow apps read the pasteboard late;
        // a too-early restore pastes the user's OLD clipboard.
        scheduleRestore(after: delay, of: ourChangeCount)
        return .posted
    }

    /// The same paste, with the transcript as a promise and the outcome read
    /// off whether anything asked for it.
    private func pasteAwaitingRead(_ text: String, markers: ItemData, snapshot: [ItemData],
                                   canContinue: @MainActor () -> Bool) async -> Result {
        let read = ReadWait()
        guard let marker = markers[Self.sessionMarker],
              let promised = pasteboard.replaceContents(with: markers, promising: text, restoringOnFailure: snapshot,
                                                       onRead: { read.settle(.read) }),
              let ourChangeCount = ownedRevision(markers) else { return .interrupted }
        awaitedRead = read

        // Nothing can have read it yet: a promise is kept on this actor, which
        // has not let go since the write. Whatever is read from here on came
        // after the key went down.
        pending = PendingRestore(snapshot: snapshot, changeCount: ourChangeCount, marker: marker)
        guard canContinue() else { return interrupt(ourChangeCount) }
        guard await postKeystroke() else {
            abandon(read)
            return failedPost(text, revision: ourChangeCount, canContinue: canContinue)
        }
        guard pending?.changeCount == ourChangeCount else {
            return Task.isCancelled && promised ? .interrupted : .posted
        }
        guard promised else {
            // No promise, so no read to wait for: the fixed delay, as ever.
            abandon(read)
            scheduleRestore(after: delay, of: ourChangeCount)
            return .posted
        }

        // For this wait, at most `delay`, the words exist on the clipboard
        // only as a promise this process keeps: a crash or a force quit now
        // leaves a clipboard that pastes nothing (quitting normally runs
        // `restoreNow`). The words are in History, and the window ends the
        // moment the promise is read or the wait writes them out.
        let posted = ContinuousClock.now
        let outcome = await read.outcome(within: delay)
        abandon(read)
        if Task.isCancelled, outcome != .read { return interrupt(ourChangeCount) }
        // Only the paste that still holds the clipboard has anything to
        // conclude. A newer paste carried our snapshot forward, and a copy the
        // user made in the meantime is theirs: declaring the text unread would
        // have the caller write over either.
        guard let pending, pending.changeCount == ourChangeCount, pasteboard.changeCount == ourChangeCount else {
            if self.pending?.changeCount == ourChangeCount { self.pending = nil }
            return .posted
        }
        switch outcome {
        case .read:
            scheduleRestore(
                after: Self.restoreWait(sincePosted: ContinuousClock.now - posted, delay: delay, grace: grace),
                of: ourChangeCount
            )
            return .read
        case .timedOut:
            guard !Task.isCancelled, canContinue() else { return interrupt(ourChangeCount) }
            // The words stay for the user's own ⌘V, written outright now: a
            // promise dies with this process. What the user had copied stays
            // in `pending`, with no timer — the next paste carries it forward
            // and restores it, and `restoreNow` gives it back at quit.
            var item = markers
            item[.string] = Data(text.utf8)
            guard pasteboard.replaceContents(with: [item], ifUnchangedSince: ourChangeCount, restoringOnFailure: pending.snapshot),
                  let revision = ownedRevision(item) else { return .interrupted }
            self.pending = PendingRestore(snapshot: pending.snapshot, changeCount: revision, marker: marker)
            return .unread
        case .cancelled:
            return interrupt(ourChangeCount)
        case .superseded:
            return .posted
        }
    }

    /// How much longer the transcript stays once its promise was read.
    ///
    /// Never less than the fixed delay would have left it: the reader may
    /// have been a clipboard manager, with the app still to come. And never
    /// less than `grace` after the read, for an app that comes back for more.
    static func restoreWait(sincePosted elapsed: Duration, delay: TimeInterval, grace: TimeInterval) -> TimeInterval {
        max(delay - elapsed / .seconds(1), grace)
    }

    private func scheduleRestore(after wait: TimeInterval, of ourChangeCount: Int) {
        restoreTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled, let self,
                  let pending = self.pending, pending.changeCount == ourChangeCount else { return }
            self.pending = nil
            self.restoreIfStillOurs(pending)
        }
    }

    private func ownedRevision(_ item: ItemData) -> Int? {
        let revision = pasteboard.changeCount
        guard pasteboard.readItems().first?[Self.sessionMarker] == item[Self.sessionMarker],
              pasteboard.changeCount == revision else { return nil }
        return revision
    }

    private func cancelPendingWork() {
        awaitedRead?.settle(.superseded)
        awaitedRead = nil
        restoreTask?.cancel()
        restoreTask = nil
    }

    /// Restore only if nothing else touched the pasteboard since our write —
    /// a user copy mid-flight wins.
    private func restoreIfStillOurs(_ pending: PendingRestore) {
        if pasteboard.changeCount == pending.changeCount,
           pasteboard.readItems().first?[Self.sessionMarker] == pending.marker {
            pasteboard.replaceContents(with: pending.snapshot, ifUnchangedSince: pending.changeCount)
        }
    }

    /// There is no timer yet when posting fails or a promise goes unread.
    /// Never restore a newer paste when a retired operation resumes late.
    private func interrupt(_ revision: Int) -> Result {
        if pending?.changeCount == revision { restoreNow() }
        return .interrupted
    }

    private func abandon(_ read: ReadWait) {
        if awaitedRead === read { awaitedRead = nil }
    }

    /// Hands the user's clipboard back now instead of when the timer says (for quitting).
    public func restoreNow() {
        cancelPendingWork()
        guard let pending else { return }
        self.pending = nil
        restoreIfStillOurs(pending)
    }

    /// A failed post can resume after another paste has taken over. Only
    /// replace our own pending write, with no suspension before copyOnly
    /// rechecks NSPasteboard.changeCount (Apple, 2026-12-28).
    private func failedPost(_ text: String, revision: Int, canContinue: @MainActor () -> Bool) -> Result {
        guard pending?.changeCount == revision else { return .interrupted }
        guard !Task.isCancelled, canContinue() else { return interrupt(revision) }
        return copyOnly(text, replacingPending: true) ? .notPosted : .interrupted
    }

    /// Puts text on the clipboard WITHOUT restore — the tier-3 floor and the
    /// focus-changed path ("Copied — press ⌘V"). Marked transient so clipboard
    /// managers don't archive transcripts (audit L22).
    @discardableResult
    public func copyOnly(_ text: String, replacingPending: Bool = false) -> Bool {
        guard !text.isEmpty else { return false }
        let revision = pasteboard.changeCount
        if replacingPending && pending?.changeCount != revision { return false }
        let snapshot = userClipboard(at: revision)
        cancelPendingWork()
        pending = nil
        var item: ItemData = [:]
        item[.string] = Data(text.utf8)
        item[Self.transientType] = Data()
        return pasteboard.replaceContents(with: [item], ifUnchangedSince: revision, restoringOnFailure: snapshot)
    }

    private func userClipboard(at revision: Int) -> [ItemData] {
        // A previous paste may still be holding the user's original items.
        if let pending, revision == pending.changeCount { return pending.snapshot }
        return Self.userItems(pasteboard.readItems())
    }

    // MARK: - Plumbing

    /// First touch of `Sauce.shared` in a process pays a one-time Text Input
    /// Sources round-trip (34–61ms measured). Inside postCmdV that lands between
    /// transcript-ready and ⌘V, so pay it once at launch instead.
    public static func warmKeyboardLayout() {
        _ = Sauce.shared
    }

    private static func postCmdV() async -> Bool {
        await SyntheticEventTag.postKeystroke(CGKeyCode(Sauce.shared.keyCode(for: .v)), flags: .maskCommand)
    }

    /// What of the clipboard is the user's to have back. Our own transcript
    /// is not (audit L23), and neither is anything marked concealed or
    /// transient: the nspasteboard.org conventions (checked 2026-12-04) make
    /// concealed data confidential and transient data not worth keeping. A
    /// password manager marks a copied password that way and clears it after a
    /// while by checking that its own write is still there. Writing it back as
    /// a fresh copy would outlive that check, so the password would stay on the
    /// clipboard indefinitely.
    static func userItems(_ items: [ItemData]) -> [ItemData] {
        items.filter { item in
            nonRestorableTypes.allSatisfy { item[$0] == nil }
        }
    }
}

/// One paste's wait to see its promise read: settled once, by whichever comes
/// first of the read, the deadline, and a newer write taking the clipboard.
@MainActor
private final class ReadWait {
    enum Outcome { case read, timedOut, superseded, cancelled }

    private var settled: Outcome?
    private var waiter: CheckedContinuation<Outcome, Never>?

    func settle(_ outcome: Outcome) {
        guard settled == nil else { return }
        settled = outcome
        waiter?.resume(returning: outcome)
        waiter = nil
    }

    func outcome(within seconds: TimeInterval) async -> Outcome {
        if let settled { return settled }
        let deadline = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if !Task.isCancelled { self?.settle(.timedOut) }
        }
        defer { deadline.cancel() }
        // Swift withTaskCancellationHandler, 2026-12-31. The handler may
        // run before registration; settle remembers the first result.
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let settled {
                    continuation.resume(returning: settled)
                } else {
                    waiter = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in self.settle(.cancelled) }
        }
    }
}
