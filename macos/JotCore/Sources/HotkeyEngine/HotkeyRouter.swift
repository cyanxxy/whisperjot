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

import CoreGraphics
import Foundation

/// The event tap's decision layer: which raw key events feed the grammar and
/// which ones the tap swallows. Pulled out of the CGEventTap callback so every
/// consume/pass-through rule is testable without a tap, a run loop, or
/// Accessibility trust. `EventTapEngine` owns one under its lock and does only
/// the CoreGraphics plumbing around it.
///
/// Pure and clock-free like `HotkeyProcessor`: callers pass timestamps.
public struct HotkeyRouter {
    /// What the tap should do with one event.
    public struct Decision: Equatable, Sendable {
        /// True ⇒ return nil from the tap (the event never reaches any app).
        public var consume: Bool
        public var effects: HotkeyProcessor.Effects

        public static let pass = Decision(consume: false, effects: .init())
    }

    static let spaceKeyCode: Int64 = 49
    static let escKeyCode: Int64 = 53

    public private(set) var key: HotkeyKey
    public private(set) var processor = HotkeyProcessor()
    /// Edge detector for the configured key's flagsChanged stream.
    public private(set) var keyIsDown = false
    /// Set by the app while a session is in flight beyond the grammar's view
    /// (transcribing/inserting, or UI-started hands-free) so Esc still cancels
    /// (audit L8/L13 — the machine supported cancel, the tap never delivered it).
    var externalPress: Int?
    /// Keys whose initial key-down we consumed (Esc, a locking Space): their
    /// autorepeats and key-up are ours too.
    private var swallowedKeyCodes: Set<Int64> = []

    public init(key: HotkeyKey = .fn) {
        self.key = key
        processor.spaceLockMinimumHold = key.spaceLockMinimumHold
    }

    public var doubleTapLockEnabled: Bool {
        get { processor.doubleTapLockEnabled }
        set { processor.doubleTapLockEnabled = newValue }
    }

    public mutating func setKey(_ newKey: HotkeyKey, at now: TimeInterval) -> HotkeyProcessor.Effects {
        // Same key ⇒ keep keyIsDown: resetting the edge detector while the user
        // is physically holding the key would swallow the coming key-up and
        // strand the session (reachable via any settings write re-applying
        // hotkey config mid-hold).
        guard key != newKey else { return .init() }
        // A press of the OLD key in progress: its key-up will never match the
        // new key, so the grammar would sit in .pressed for good — recording
        // without end, and the new key's first press ignored as a duplicate
        // down. End the press here, as if released now: a hold finalizes (the
        // words are kept), a tap is a tap.
        let wasDown = keyIsDown
        key = newKey
        processor.spaceLockMinimumHold = newKey.spaceLockMinimumHold
        keyIsDown = false
        // Even a synthetic release of the previous binding cannot supply
        // the first tap of a gesture on the new key.
        defer { processor.invalidateTapWindow() }
        guard wasDown || processor.isKeyHeld else { return .init() }
        return processor.handle(.hotkeyUp, at: now)
    }

    /// A stopped tap cannot see releases. Keep the binding and both
    /// increasing IDs so an old reset cannot match the next press.
    mutating func retire() {
        keyIsDown = false
        swallowedKeyCodes.removeAll()
        externalPress = nil
        processor.reset(press: processor.press)
        processor.invalidateTapWindow()
    }

    /// The coordinator refused `press`'s .begin — the grammar's session is phantom.
    public mutating func resetGrammar(press: Int) {
        processor.reset(press: press)
    }

    /// The coordinator stopped capturing `press`'s session by other means (see
    /// `HotkeyProcessor.sessionEnded`).
    public mutating func sessionEnded(press: Int) -> HotkeyProcessor.Effects {
        processor.sessionEnded(press: press)
    }

    /// The tap was off (disabled by timeout / user input) and has just been
    /// re-enabled: events from the gap are gone for good. If the key-up was
    /// among them, the grammar still thinks the key is held — recording runs
    /// forever, the next Space is swallowed as a lock, and the next press is
    /// mistaken for a duplicate edge and passes through. Feed the missing up.
    /// A key-down missed in the gap is NOT synthesized: the user may be holding
    /// the key for something else, and starting a recording on a guess is worse
    /// than waiting for the next real press.
    public mutating func resync(keyPhysicallyDown: Bool, at now: TimeInterval) -> HotkeyProcessor.Effects {
        guard keyIsDown || processor.isKeyHeld, !keyPhysicallyDown else { return .init() }
        keyIsDown = false
        return processor.handle(.hotkeyUp, at: now)
    }

    mutating func doubleTapTimeout(armedBy timer: HotkeyProcessor.Effects, at now: TimeInterval) -> HotkeyProcessor.Effects {
        guard processor.press == timer.press, processor.timerID == timer.timerID else { return .init() }
        return doubleTapTimeout(at: now)
    }

    public mutating func doubleTapTimeout(at now: TimeInterval) -> HotkeyProcessor.Effects {
        processor.handle(.doubleTapTimeout, at: now)
    }

    // MARK: - Events

    public mutating func flagsChanged(keyCode: Int64, flags: CGEventFlags, at now: TimeInterval) -> Decision {
        guard keyCode == key.keyCode else { return .pass }
        let isDown = key.isDown(in: flags)
        guard isDown != keyIsDown else { return .pass }
        keyIsDown = isDown
        let fx = processor.handle(isDown ? .hotkeyDown : .hotkeyUp, at: now)
        return Decision(consume: true, effects: fx) // this key is ours
    }

    /// A non-synthetic key-down (the engine filters Jot's own tagged ⌘V first).
    public mutating func keyDown(
        keyCode: Int64, flags: CGEventFlags, isAutorepeat: Bool, at now: TimeInterval
    ) -> Decision {
        // Autorepeats are echoes, not intent: a key held down before the
        // session started must not abort it, and repeated Space/Esc must not
        // re-fire gestures (audit #14). But the echo of a press we swallowed is
        // swallowed too — otherwise an Esc held a beat too long drops vim out of
        // insert mode, and a lingering Space-lock types spaces mid-dictation.
        if isAutorepeat {
            return swallowedKeyCodes.contains(keyCode) ? Decision(consume: true, effects: .init()) : .pass
        }
        // A fresh press starts over: a stale entry (its key-up lost while the
        // tap was off) must not outlive the next real press of that key.
        swallowedKeyCodes.remove(keyCode)
        let decision = classifyKeyDown(keyCode: keyCode, flags: flags, at: now)
        if decision.consume { swallowedKeyCodes.insert(keyCode) }
        return decision
    }

    /// A non-synthetic key-up: swallowed only when we swallowed its key-down —
    /// the app never saw that press, so it must not see the release either.
    /// Every other key-up passes untouched.
    public mutating func keyUp(keyCode: Int64) -> Decision {
        swallowedKeyCodes.remove(keyCode) != nil ? Decision(consume: true, effects: .init()) : .pass
    }

    private mutating func classifyKeyDown(keyCode: Int64, flags: CGEventFlags, at now: TimeInterval) -> Decision {
        // Space while the dictation key is physically held = hands-free lock —
        // unless another ⌘/⌥/⌃ is down too (a chord, never the gesture), or a
        // sided-modifier key was pressed only just now (⌘Space and friends: the
        // grammar reads it as an accidental chord). Either way that Space is the
        // user's, so it passes through; only a Space that locked is consumed.
        if keyCode == Self.spaceKeyCode, processor.isKeyHeld, !key.hasOtherModifiers(in: flags) {
            let fx = processor.handle(.spaceLock, at: now)
            return Decision(consume: fx.intents == [.lockIn], effects: fx)
        }
        // Esc cancels grammar sessions AND externally-tracked ones
        // (in-flight transcription, UI-started hands-free).
        if keyCode == Self.escKeyCode, let externalPress, !processor.isSessionActive {
            var fx = HotkeyProcessor.Effects()
            fx.intents = [.cancel]
            fx.press = externalPress
            return Decision(consume: true, effects: fx)
        }
        guard processor.isSessionActive else { return .pass }
        if keyCode == Self.escKeyCode {
            let fx = processor.handle(.escDown, at: now)
            return Decision(consume: true, effects: fx) // consume Esc only while dictating
        }
        let fx = processor.handle(.otherKeyDown, at: now)
        return Decision(consume: false, effects: fx) // typing passes through
    }
}
