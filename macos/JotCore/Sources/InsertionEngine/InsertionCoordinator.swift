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

/// The insertion ladder. The words go where the cursor is when they are
/// ready: the user's call is "never make me press ⌘V". So:
///
///   target: the app in front NOW, not the one in front at key-down. Switching
///           apps while it transcribes sends the words to the app switched to.
///   guard:  secure input active, or a password field → refuse entirely, no
///           clipboard leak (F18)
///
///   tier 1: AX kAXSelectedTextAttribute with read-back verification
///   tier 2: pasteboard + synthesized ⌘V with guarded restore, into whatever
///           has the keys (a launcher panel the user is typing in included)
///   tier 3: the clipboard and the "press ⌘V" hint, only when macOS makes the
///           paste impossible (no Accessibility permission to post keys) — or,
///           with pastes checked, when the ⌘V went out and no app took the text
///
///   then:   Return, when the user asked for it (`SettingsStore.submitsAfterInsert`)
///           and only after an insert this ladder can vouch for: read back
///           through AX, or pasted and seen read. It has to be in the app the
///           dictation began in and that is still in front: a Return that
///           follows the user to another app, or into a launcher panel, sends
///           or runs something they never looked at.
public struct InsertionCoordinator: TextInserting {
    /// The pause between an AX insert and the Return. 50 ms is Handy's figure
    /// (`cjpais/Handy`, `clipboard.rs`, MIT), carried over on their evidence.
    public static let submitDelay: Duration = .milliseconds(50)
    /// The pause between a confirmed paste (`.read`) and Return: matches
    /// `PasteInserter.readGrace` (200 ms) so if a clipboard manager fulfilled
    /// the promise first, a slower target app still finishes pasting before
    /// Return lands.
    public static let pasteSubmitDelay: Duration = .milliseconds(Int(PasteInserter.readGrace * 1_000))

    private let paster: PasteInserter
    private let axInsert: @MainActor (String, DictationContext) async -> AXInserter.Result
    private let isSecureInputActive: @MainActor () -> Bool
    private let frontmostApp: @MainActor () -> DictationContext?
    private let canPostKeystrokes: @MainActor () -> Bool
    /// The field that has the keys, or nil when the app will not say.
    private let focusedField: @MainActor () -> AXUIElement?
    private let submits: @MainActor () -> Bool
    private let submitDelay: Duration
    private let pasteSubmitDelay: Duration
    private let postReturn: @MainActor () async -> Bool

    /// Every coordinator shares `PasteInserter.shared` — the pending clipboard
    /// restore must be visible to the next paste, whoever starts it.
    @MainActor
    public init() {
        self.init(
            paster: .shared,
            axInsert: { text, context in
                await AXInserter.insert(text, targetPID: context.targetPID, bundleID: context.targetAppBundleID)
            },
            isSecureInputActive: { SecureInput.isActive },
            frontmostApp: {
                NSWorkspace.shared.frontmostApplication.map {
                    DictationContext(targetAppBundleID: $0.bundleIdentifier, targetAppName: $0.localizedName, targetPID: $0.processIdentifier)
                }
            },
            canPostKeystrokes: { CGPreflightPostEventAccess() },
            focusedField: {
                let system = AXUIElementCreateSystemWide()
                AXUIElementSetMessagingTimeout(system, 0.25)
                return AXElement.elementAttribute(kAXFocusedUIElementAttribute, of: system)
            },
            submits: { SettingsStore().submitsAfterInsert },
            submitDelay: InsertionCoordinator.submitDelay,
            pasteSubmitDelay: InsertionCoordinator.pasteSubmitDelay,
            postReturn: Self.postReturn
        )
    }

    init(
        paster: PasteInserter,
        axInsert: @escaping @MainActor (String, DictationContext) async -> AXInserter.Result,
        isSecureInputActive: @escaping @MainActor () -> Bool,
        frontmostApp: @escaping @MainActor () -> DictationContext?,
        canPostKeystrokes: @escaping @MainActor () -> Bool,
        focusedField: @escaping @MainActor () -> AXUIElement? = { nil },
        submits: @escaping @MainActor () -> Bool = { false },
        submitDelay: Duration = InsertionCoordinator.submitDelay,
        pasteSubmitDelay: Duration? = nil,
        postReturn: @escaping @MainActor () async -> Bool = { false }
    ) {
        self.paster = paster
        self.axInsert = axInsert
        self.isSecureInputActive = isSecureInputActive
        self.frontmostApp = frontmostApp
        self.canPostKeystrokes = canPostKeystrokes
        self.focusedField = focusedField
        self.submits = submits
        self.submitDelay = submitDelay
        self.pasteSubmitDelay = pasteSubmitDelay ?? submitDelay
        self.postReturn = postReturn
    }

    /// Inserts `text` at the cursor. Pass `allowSubmit: false` for manual
    /// re-pastes ("Paste Last Transcript"), which go to whatever app happens to
    /// be in front, and for text with words missing, which the user has to read
    /// before it is sent.
    @MainActor
    public func insert(_ text: String, context: DictationContext, allowSubmit: Bool) async -> InsertionOutcome {
        guard !Task.isCancelled else { return .frontmostChanged }
        // Secure input — the transcript stays in History only.
        if isSecureInputActive() {
            Log.insertion.warning("secure input active at insert time — refusing (text in History only)")
            return .blockedSecureField
        }

        // The target is the app in front now; the session's screen terms ride along.
        var target = context
        let front = frontmostApp()
        // The AX write itself can suspend for read-back. Taking this first
        // sample after the wait would authorize Return in a second field.
        let field = focusedField()
        func sameTarget() -> Bool {
            guard !Task.isCancelled, frontmostApp()?.targetPID == front?.targetPID else { return false }
            guard let field else { return true }
            guard let current = focusedField() else { return false }
            return CFEqual(field, current)
        }
        var mayEndWithReturn = allowSubmit && context.targetPID != nil && front?.targetPID == context.targetPID
        if let front, front.targetPID != context.targetPID {
            Log.insertion.info("frontmost changed since dictation began — inserting into \(front.targetAppName ?? "?", privacy: .private) instead")
            target = DictationContext(
                targetAppBundleID: front.targetAppBundleID,
                targetAppName: front.targetAppName,
                targetPID: front.targetPID,
                screenTerms: context.screenTerms
            )
        }

        // Tier 1: AX direct insertion.
        switch await axInsert(text, target) {
        case .landed:
            Log.insertion.info("inserted via AX")
            if mayEndWithReturn { await submit(after: submitDelay, sameTarget: sameTarget) }
            return .inserted
        case .secureField:
            // A password field without system secure input — same refusal,
            // same no-clipboard rule as the guard.
            return .blockedSecureField
        case .focusElsewhere:
            // A launcher panel (Spotlight, Raycast) holds the keys: that is
            // where the user's cursor is, so that is where the ⌘V goes.
            Log.insertion.info("keys are with another app's panel — pasting there")
            mayEndWithReturn = false
        case .focusUnknown, .notPossible:
            break
        }

        // Secure input re-check, immediately before the clipboard write and ⌘V:
        // a password prompt that came up during the AX attempt must not receive
        // the transcript (nor the clipboard hold it).
        if isSecureInputActive() {
            Log.insertion.warning("secure input came on during AX attempt — refusing (text in History only)")
            return .blockedSecureField
        }
        guard sameTarget() else { return .frontmostChanged }

        // Without Accessibility the system drops our ⌘V without a word, yet the
        // post "succeeds" — that read as inserted, and the clipboard restore
        // then took the transcript away too. A rebuilt ad-hoc binary loses its
        // grant exactly this way. CGPreflightPostEventAccess (macOS 10.15+,
        // CoreGraphics; Apple's reference has a declaration only, checked
        // 2026-10-18) is the check for event posting specifically. The one case
        // left for "press ⌘V": macOS itself forbids the paste.
        guard canPostKeystrokes() else {
            Log.insertion.warning("not allowed to post keystrokes (Accessibility) — clipboard, no ⌘V")
            return paster.copyOnly(text) ? .fellBackToClipboard : .frontmostChanged
        }

        // Tier 2: paste. `.posted` means only that the ⌘V went out — there is
        // no OS-level delivery receipt for synthetic paste (industry-wide
        // floor; the text also stays recoverable in History). With pastes
        // checked the clipboard says more: `.read` is still not proof the app
        // was the reader, but `.unread` is proof that no app was.
        switch await paster.paste(text, canContinue: { sameTarget() && !isSecureInputActive() }) {
        case .posted:
            Log.insertion.info("⌘V posted (delivery is best-effort)")
            return .inserted
        case .read:
            Log.insertion.info("⌘V posted and the clipboard was read")
            if mayEndWithReturn { await submit(after: max(submitDelay, pasteSubmitDelay), sameTarget: sameTarget) }
            return .inserted
        case .unread:
            // Already the clipboard floor, and not via `copyOnly`: that would
            // drop the clipboard the user had, which the paster still holds.
            Log.insertion.warning("⌘V posted but nothing read the clipboard — leaving the text there until the next paste")
            return .fellBackToClipboard
        case .notPosted:
            // The paster committed the fallback while it still owned this revision.
            return .fellBackToClipboard
        case .interrupted:
            return isSecureInputActive() ? .blockedSecureField : .frontmostChanged
        }
    }

    /// Presses Return in `target` if the user asked for that. The app and
    /// secure input are checked again after the pause: either can change in
    /// it, and this keystroke is the one that cannot be taken back.
    @MainActor
    private func submit(after delay: Duration, sameTarget: @MainActor () -> Bool) async {
        guard !Task.isCancelled, submits() else { return }
        // Task.sleep(for:) throws on cancellation (Swift reference, 2026-12-31).
        do { try await Task.sleep(for: delay) } catch { return }
        guard sameTarget(), !isSecureInputActive(), submits() else { return }
        if await postReturn() {
            Log.insertion.info("pressed Return after the insert")
        } else {
            Log.insertion.warning("could not press Return after the insert")
        }
    }

    /// Return by its position on the keyboard (`kVK_Return`, same on every
    /// layout), tagged with cleared flags so a held dictation modifier cannot
    /// turn it into ⇧Return or ⌥Return.
    private static func postReturn() async -> Bool {
        await SyntheticEventTag.postKeystroke(CGKeyCode(kVK_Return), flags: [])
    }
}
