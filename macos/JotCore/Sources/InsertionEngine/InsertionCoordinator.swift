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
import Foundation

/// The 3-tier ladder with the two guards that fix Wispr's most-reported bugs:
///
///   guard 1: frontmost app changed since dictation started → NEVER paste blind
///            (text goes to the clipboard; the HUD offers it — F17)
///   guard 2: secure input active → refuse entirely, no clipboard leak (F18)
///
///   tier 1: AX kAXSelectedTextAttribute with read-back verification
///   tier 2: pasteboard + synthesized ⌘V with guarded restore
///   tier 3: text left on the clipboard, visible hint
public struct InsertionCoordinator: TextInserting {
    private let paster: PasteInserter
    private let axInsert: @MainActor (String, DictationContext) async -> AXInserter.Result
    private let isSecureInputActive: @MainActor () -> Bool
    private let frontmostPID: @MainActor () -> pid_t?
    private let canPostKeystrokes: @MainActor () -> Bool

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
            frontmostPID: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
            canPostKeystrokes: { CGPreflightPostEventAccess() }
        )
    }

    init(
        paster: PasteInserter,
        axInsert: @escaping @MainActor (String, DictationContext) async -> AXInserter.Result,
        isSecureInputActive: @escaping @MainActor () -> Bool,
        frontmostPID: @escaping @MainActor () -> pid_t?,
        canPostKeystrokes: @escaping @MainActor () -> Bool
    ) {
        self.paster = paster
        self.axInsert = axInsert
        self.isSecureInputActive = isSecureInputActive
        self.frontmostPID = frontmostPID
        self.canPostKeystrokes = canPostKeystrokes
    }

    @MainActor
    public func insert(_ text: String, context: DictationContext) async -> InsertionOutcome {
        // Guard 2: secure input — the transcript stays in History only.
        if isSecureInputActive() {
            Log.insertion.warning("secure input active at insert time — refusing (text in History only)")
            return .blockedSecureField
        }

        // Guard 1: is the user still where they started dictating?
        if let expectedPID = context.targetPID, let front = frontmostPID(), front != expectedPID {
            Log.insertion.info("frontmost changed (\(context.targetAppName ?? "?", privacy: .private) → pid \(front)) — no blind paste")
            paster.copyOnly(text)
            return .frontmostChanged
        }

        // Tier 1: AX direct insertion.
        switch await axInsert(text, context) {
        case .landed:
            Log.insertion.info("inserted via AX")
            return .inserted
        case .focusElsewhere:
            // PROVEN focus theft — a blind ⌘V would paste into the thief.
            // Same treatment as the frontmost-changed guard: chip, never blind.
            paster.copyOnly(text)
            return .frontmostChanged
        case .secureField:
            // A password field without system secure input — same refusal,
            // same no-clipboard rule as guard 2.
            return .blockedSecureField
        case .unverified, .focusUnknown:
            // The AX write may already have landed, or we can't say where the
            // keys would go. Either way a ⌘V could be wrong; the clipboard +
            // chip lets the user finish it if it didn't.
            paster.copyOnly(text)
            return .fellBackToClipboard
        case .notPossible:
            break
        }

        // Guard 1 re-check: the AX attempt takes up to ~350ms — a ⌘Tab in that
        // window would land the ⌘V in the wrong app (production pass 2).
        if let expectedPID = context.targetPID, let nowFront = frontmostPID(), nowFront != expectedPID {
            Log.insertion.info("frontmost changed during AX attempt — no blind paste")
            paster.copyOnly(text)
            return .frontmostChanged
        }

        // Guard 2 re-check, immediately before the clipboard write and ⌘V: a
        // password prompt that came up during the AX attempt must not receive
        // the transcript (nor the clipboard hold it).
        if isSecureInputActive() {
            Log.insertion.warning("secure input came on during AX attempt — refusing (text in History only)")
            return .blockedSecureField
        }

        // Without Accessibility the system drops our ⌘V without a word, yet the
        // post "succeeds" — that read as inserted, and the clipboard restore
        // then took the transcript away too. A rebuilt ad-hoc binary loses its
        // grant exactly this way. CGPreflightPostEventAccess (macOS 10.15+,
        // CoreGraphics; Apple's reference has a declaration only, checked
        // 2026-10-18) is the check for event posting specifically.
        guard canPostKeystrokes() else {
            Log.insertion.warning("not allowed to post keystrokes (Accessibility) — clipboard, no ⌘V")
            paster.copyOnly(text)
            return .fellBackToClipboard
        }

        // Tier 2: guarded paste. Note: "true" means the ⌘V was POSTED — there is
        // no OS-level delivery receipt for synthetic paste (industry-wide floor;
        // the text also stays recoverable in History).
        if await paster.paste(text) {
            Log.insertion.info("⌘V posted (delivery is best-effort)")
            return .inserted
        }

        // Tier 3: clipboard floor.
        paster.copyOnly(text)
        return .fellBackToClipboard
    }
}
