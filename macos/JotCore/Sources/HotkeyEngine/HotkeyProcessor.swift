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

/// The pure hotkey grammar (Wispr style — critic reconciliation #1):
///
///   hold ≥ 0.3s            → push-to-talk: key-up finalizes
///   tap, tap (≤ 0.35s gap) → hands-free lock: press again finalizes
///   single tap             → coaching hint, session quietly cancelled
///   Esc                    → cancel
///   other key < 1s in      → accidental chord, silent abort
///
/// Recording ALWAYS starts on the first key-down (`.begin`) so no audio is ever
/// lost while the grammar disambiguates. Between the taps of a double-tap the
/// session keeps recording.
///
/// Pure and clock-free: callers pass monotonic timestamps; timers are returned as
/// effects and fed back in as `.doubleTapTimeout`. Exhaustively unit-tested.
public struct HotkeyProcessor {
    public enum Event: Equatable, Sendable {
        case hotkeyDown
        case hotkeyUp
        case escDown
        case otherKeyDown
        /// Space pressed while the hotkey is physically held — the hands-free
        /// gesture ("hold, tap Space, let go"). Timing-free for fn; see
        /// `spaceLockMinimumHold` for the sided-modifier keys.
        case spaceLock
        /// The double-tap window expired (fed back by the timer the caller armed).
        case doubleTapTimeout
    }

    public struct Effects: Equatable, Sendable {
        public var intents: [HotkeyIntent] = []
        /// The press these intents belong to (see `HotkeyProcessor.press`).
        public var press = 0
        /// Arm the double-tap timer to fire after this many seconds (nil = leave as-is).
        public var armTimer: TimeInterval?
        public var disarmTimer = false
        var timerID: Int?
    }

    public enum Phase: Equatable, Sendable {
        case idle
        /// Key physically down, classification pending (hold vs tap).
        case pressed(downAt: TimeInterval, sessionStartAt: TimeInterval)
        /// First short tap released; waiting for a possible second tap. Still recording.
        case pendingSecondTap(sessionStartAt: TimeInterval)
        /// Hands-free.
        case locked
    }

    public private(set) var phase: Phase = .idle

    /// Counts presses that start a session (an idle key-down). The grammar and
    /// the coordinator run on different threads and speak by posted messages,
    /// so a reset or a session-ended notice can arrive after the user has
    /// already pressed again; each one names the press it is about, and one
    /// about an earlier press is ignored. Otherwise a late reset lands on the
    /// live press and leaves a recording that only Esc ends.
    public private(set) var press = 0

    /// Snap back to idle after the coordinator REFUSES a begin (secure field,
    /// busy) — otherwise a Space-lock on the phantom session strands the grammar
    /// in .locked and silently eats the next dictation attempt. Ignored when
    /// `press` is not the current press.
    public mutating func reset(press: Int) {
        guard press == self.press else { return }
        phase = .idle
        swallowNextUp = false
    }

    /// The coordinator ended `press`'s session by other means — pill stop, the
    /// recording cap, engine death, a disk failure, sleep. A grammar left in
    /// `.locked` would keep claiming every Esc system-wide and read the next
    /// press as a stop (`.finalize`) instead of a start, so the next dictation
    /// records nothing. Drop whatever the grammar still holds. A key still
    /// down goes inert: its session is over, so its release does nothing and a
    /// Space tapped meanwhile is just a Space, not a lock on no session that
    /// eats the next press. A notice about an earlier press changes nothing.
    public mutating func sessionEnded(press: Int) -> Effects {
        var fx = Effects()
        fx.press = self.press
        guard press == self.press else { return fx }
        switch phase {
        case .idle:
            break
        case .pressed:
            phase = .idle
            swallowNextUp = true
        case .pendingSecondTap:
            phase = .idle
            swallowNextUp = false
            fx.disarmTimer = true
        case .locked:
            // A Space-lock whose key is still down: its release lands on .idle
            // and is inert there, which is exactly what it should be.
            phase = .idle
            swallowNextUp = false
        }
        return fx
    }
    /// When off, a short tap hints immediately and never arms the double-tap
    /// window — for users who find tap-tap colliding with quick holds.
    /// Default OFF since dogfood: firm taps routinely exceed the hold threshold,
    /// misreading tap-tap as hold→finalize. Space-while-holding replaced it.
    public var doubleTapLockEnabled = false {
        didSet {
            if !doubleTapLockEnabled { invalidateTapWindow() }
        }
    }

    // A late second tap can open another window on the same recording.
    // The press alone cannot distinguish the two dispatched timers.
    private(set) var timerID = 0
    private var secondTapDeadline: TimeInterval?

    mutating func invalidateTapWindow() {
        secondTapDeadline = nil
    }

    /// A Space arriving sooner than this into the press is a chord, not the
    /// lock (`HotkeyKey.spaceLockMinimumHold`; 0 for fn = timing-free).
    public var spaceLockMinimumHold: TimeInterval = 0
    /// True while the hotkey is physically down (the Space-lock gesture window).
    public var isKeyHeld: Bool {
        if case .pressed = phase { return true }
        return false
    }
    /// True whenever a dictation session is in flight from the hotkey's perspective —
    /// the event tap uses this to decide whether to intercept Esc.
    public var isSessionActive: Bool { phase != .idle }
    /// When set, the next key-up of the hotkey belongs to an already-classified press
    /// (lock stop, cancel, abort) and must be swallowed without effects.
    private var swallowNextUp = false

    public init() {}

    public mutating func handle(_ event: Event, at now: TimeInterval) -> Effects {
        var fx = Effects()
        switch (phase, event) {

        // MARK: idle
        case (.idle, .hotkeyDown):
            press += 1
            phase = .pressed(downAt: now, sessionStartAt: now)
            swallowNextUp = false
            fx.intents = [.begin]

        case (.idle, .hotkeyUp):
            // Residual up from a press we already classified (lock stop, cancel…).
            swallowNextUp = false

        case (.idle, _):
            break

        // MARK: pressed (key down, disambiguating)
        case (.pressed(let downAt, let startAt), .hotkeyUp):
            if swallowNextUp {
                swallowNextUp = false
                break
            }
            if now - downAt >= HotkeyTuning.holdThreshold {
                phase = .idle
                fx.intents = [.finalize]
            } else if doubleTapLockEnabled {
                secondTapDeadline = now + HotkeyTuning.doubleTapWindow
                phase = .pendingSecondTap(sessionStartAt: startAt)
                timerID += 1
                fx.timerID = timerID
                fx.armTimer = HotkeyTuning.doubleTapWindow
            } else {
                phase = .idle
                fx.intents = [.shortTapHint]
            }

        case (.pressed, .escDown):
            phase = .idle
            swallowNextUp = true
            fx.intents = [.cancel]

        case (.pressed(_, let startAt), .otherKeyDown):
            if now - startAt < HotkeyTuning.interruptionWindow {
                phase = .idle
                swallowNextUp = true
                fx.intents = [.abortAccidental]
            }
            // After the window: user is deliberately chording/typing mid-hold — keep going.

        case (.pressed(let downAt, _), .spaceLock) where now - downAt < spaceLockMinimumHold:
            // A sided-modifier hotkey + a quick Space is ⌘Space/⌃Space/⌥Space,
            // a system chord the user meant — the caller passes the Space
            // through, and here it is just another key.
            fx = handle(.otherKeyDown, at: now)

        case (.pressed, .spaceLock):
            // Hold + tap Space = hands-free, no timing window. The fn release that
            // follows belongs to this gesture and must not finalize.
            phase = .locked
            swallowNextUp = true
            fx.intents = [.lockIn]

        case (.pressed, .hotkeyDown), (.pressed, .doubleTapTimeout):
            break

        // MARK: pendingSecondTap (short tap released, window open, still recording)
        case (.pendingSecondTap, .hotkeyDown):
            fx.disarmTimer = true
            // The timer callback can be late. Capture is still running, so
            // classify a fresh hold without starting a second recorder.
            guard let deadline = secondTapDeadline, now < deadline else {
                phase = .pressed(downAt: now, sessionStartAt: now)
                break
            }
            phase = .locked
            swallowNextUp = true
            fx.intents = [.lockIn]

        case (.pendingSecondTap, .doubleTapTimeout):
            phase = .idle
            fx.intents = [.shortTapHint]

        case (.pendingSecondTap, .escDown):
            phase = .idle
            fx.intents = [.cancel]
            fx.disarmTimer = true

        case (.pendingSecondTap, .otherKeyDown):
            phase = .idle
            fx.disarmTimer = true
            // Always accidental, by arithmetic: this phase is only entered
            // after a press SHORTER than holdThreshold (0.30) and lasts at
            // most doubleTapWindow (0.50), so the session can never be older
            // than 0.80s here — inside interruptionWindow (1.0). The
            // alternative `.cancel` arm this used to carry was unreachable.
            // `testPendingSecondTapIsAlwaysInsideTheInterruptionWindow` fails
            // if the tuning ever makes that untrue.
            fx.intents = [.abortAccidental]

        case (.pendingSecondTap, .hotkeyUp):
            swallowNextUp = false

        case (.pendingSecondTap, .spaceLock):
            break // key not held — Space types normally

        // MARK: locked (hands-free)
        case (.locked, .hotkeyDown):
            phase = .idle
            swallowNextUp = true
            fx.intents = [.finalize]

        case (.locked, .escDown):
            phase = .idle
            fx.intents = [.cancel]

        case (.locked, .hotkeyUp):
            swallowNextUp = false

        case (.locked, .otherKeyDown), (.locked, .doubleTapTimeout), (.locked, .spaceLock):
            break
        }
        fx.press = press
        return fx
    }
}
