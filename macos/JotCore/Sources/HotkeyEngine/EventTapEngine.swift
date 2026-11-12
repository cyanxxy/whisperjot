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
import CoreGraphics
import Foundation

/// Owns the system-wide CGEventTap that powers the bare-modifier dictation key.
///
/// Design (docs/design/architecture.md — HotkeyEngine):
///  - Dedicated thread with its own CFRunLoop; the callback only classifies events,
///    runs the pure `HotkeyProcessor` under a lock (microseconds), and forwards
///    intents to the owner via a closure.
///  - Consumes the configured key's flagsChanged events (that's what makes fn *ours*)
///    and Esc key-downs, but ONLY while a session is active — plus the autorepeats
///    and key-up of any key-down it swallowed. Everything else passes.
///  - Self-healing: re-enables on kCGEventTapDisabledBy* and polls tapIsEnabled
///    every 5s — a non-nil tap is not a healthy tap.
///
/// `@unchecked Sendable` for the same reason as `AudioCaptureEngine`: the tap
/// callback runs on its own CFRunLoop thread and cannot await, so `router` sits
/// behind `lock` and the timers are confined to `timerQueue` (audit L17 — an
/// unsynchronized `DispatchSourceTimer` mutation is a crash). Swift cannot
/// check that; new mutable state has to join one of those two disciplines.
public final class EventTapEngine: @unchecked Sendable {
    public enum State: Equatable {
        case stopped
        /// Tap creation failed — Accessibility permission is missing.
        case permissionDenied
        case running
    }

    /// The tap's state, readable from any thread.
    ///
    /// This and the three handles below are written on the TAP thread
    /// (`threadMain`) and read on the caller's, so they live behind `lock` like
    /// `router` — the discipline this type's own documentation sets out.
    /// Unsynchronized, `start()`'s spin on `state` could miss the tap thread's
    /// write and report failure with the tap live, leaving "Finish setup to
    /// enable the dictation key" up until the 5s health poll corrected it.
    public var state: State { lock.withLock { _state } }
    private var _state: State = .stopped

    /// Called with each intent and the press it belongs to, on an arbitrary
    /// internal thread — the owner hops to the main actor, and hands the press
    /// back with `resetGrammar` and `sessionEnded`.
    public var onIntent: ((HotkeyIntent, Int) -> Void)?
    /// Called when the tap had to be revived (telemetry for the #1 field failure).
    public var onTapRevived: (() -> Void)?

    private let lock = NSLock()
    /// Every consume/pass decision lives here (pure, tested); guarded by `lock`.
    private var router: HotkeyRouter

    /// The live tap port, or nil once stopped. Read from the tap thread and
    /// from `timerQueue`, so it goes through the lock like everything else.
    private var tapPort: CFMachPort? { lock.withLock { _tapPort } }
    private var _tapThread: Thread?
    private var _tapPort: CFMachPort?
    private var _runLoop: CFRunLoop?
    private let timerQueue = DispatchQueue(label: "com.ammaar.jot.hotkey.timer")
    private var doubleTapTimer: DispatchSourceTimer?
    private var healthTimer: DispatchSourceTimer?

    public init(key: HotkeyKey = .fn) {
        self.router = HotkeyRouter(key: key)
    }

    deinit {
        stop()
    }

    public func setKey(_ newKey: HotkeyKey) {
        lock.lock()
        let fx = router.setKey(newKey, at: ProcessInfo.processInfo.systemUptime)
        lock.unlock()
        apply(fx)
    }

    public func setDoubleTapLockEnabled(_ enabled: Bool) {
        lock.lock()
        router.doubleTapLockEnabled = enabled
        lock.unlock()
    }

    /// The coordinator refused `press`'s .begin — the grammar's session is phantom.
    public func resetGrammar(press: Int) {
        lock.lock()
        router.resetGrammar(press: press)
        lock.unlock()
    }

    /// The coordinator stopped capturing `press`'s session without the
    /// grammar's say-so (pill stop, cap, engine death, sleep) — release any
    /// lock the grammar still holds.
    public func sessionEnded(press: Int) {
        lock.lock()
        let fx = router.sessionEnded(press: press)
        lock.unlock()
        apply(fx)
    }

    public func setExternalSessionActive(_ active: Bool) {
        lock.lock()
        router.externalSessionActive = active
        lock.unlock()
    }

    /// Starts the tap. Returns false (state == .permissionDenied) without Accessibility trust.
    /// Safe to call again after the user grants Accessibility (onboarding flow).
    @discardableResult
    public func start() -> Bool {
        lock.withLock {
            if _state == .permissionDenied {
                _tapThread = nil
                _state = .stopped
            }
        }
        guard lock.withLock({ _tapThread == nil }) else { return state == .running }

        let thread = Thread { [weak self] in
            self?.threadMain()
        }
        thread.name = "com.ammaar.jot.eventtap"
        thread.qualityOfService = .userInteractive
        lock.withLock { _tapThread = thread }
        thread.start()

        // Wait briefly for the thread to report tap creation success/failure.
        let deadline = Date().addingTimeInterval(2)
        while state == .stopped && Date() < deadline {
            usleep(10_000)
        }
        if state == .running {
            startHealthTimer()
        }
        return state == .running
    }

    public func stop() {
        doubleTapTimer?.cancel(); doubleTapTimer = nil
        healthTimer?.cancel(); healthTimer = nil
        let (runLoop, tapPort): (CFRunLoop?, CFMachPort?) = lock.withLock {
            let handles = (_runLoop, _tapPort)
            _tapPort = nil
            _runLoop = nil
            _tapThread = nil
            _state = .stopped
            return handles
        }
        if let runLoop { CFRunLoopStop(runLoop) }
        // Disabled only after the handle is out of reach of the tap thread, so
        // the health poll cannot re-enable a port that is about to be dropped.
        if let tapPort { CGEvent.tapEnable(tap: tapPort, enable: false) }
    }

    // MARK: - Tap thread

    private func threadMain() {
        // keyUp only so the release of a key we swallowed (Esc, a locking Space)
        // is swallowed with it; every other key-up passes straight through.
        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let engine = Unmanaged<EventTapEngine>.fromOpaque(userInfo).takeUnretainedValue()
                return engine.handle(type: type, event: event)
            },
            userInfo: selfPtr
        ) else {
            Log.hotkey.error("EventTapEngine: tap creation failed — Accessibility not granted")
            lock.withLock { _state = .permissionDenied }
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        // Published last, and together: `start()` is spinning on `_state`, and
        // a reader that sees `.running` must already be able to see the port.
        lock.withLock {
            _tapPort = tap
            _runLoop = CFRunLoopGetCurrent()
            _state = .running
        }
        Log.hotkey.info("EventTapEngine: tap running (key=\(self.currentKey.rawValue, privacy: .public))")
        CFRunLoopRun()
        Log.hotkey.info("EventTapEngine: run loop exited")
    }

    // MARK: - Event classification (tap thread)

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // Tap health: the OS silently disables taps that are slow or during login events.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tapPort {
                CGEvent.tapEnable(tap: tapPort, enable: true)
                Log.hotkey.warning("EventTapEngine: tap disabled by \(type == .tapDisabledByTimeout ? "timeout" : "user input", privacy: .public) — re-enabled")
                resyncKeyState()
                onTapRevived?()
            }
            return Unmanaged.passUnretained(event)
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let now = ProcessInfo.processInfo.systemUptime

        let decision: HotkeyRouter.Decision
        switch type {
        case .flagsChanged:
            lock.lock()
            decision = router.flagsChanged(keyCode: keyCode, flags: event.flags, at: now)
            lock.unlock()

        case .keyDown:
            // Our own synthetic events (the InsertionEngine's ⌘V) are tagged with a
            // magic userData value and must never feed the grammar.
            guard event.getIntegerValueField(.eventSourceUserData) != SyntheticEventTag.magic else {
                return Unmanaged.passUnretained(event)
            }
            let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            lock.lock()
            decision = router.keyDown(keyCode: keyCode, flags: event.flags, isAutorepeat: isAutorepeat, at: now)
            lock.unlock()

        case .keyUp:
            guard event.getIntegerValueField(.eventSourceUserData) != SyntheticEventTag.magic else {
                return Unmanaged.passUnretained(event)
            }
            lock.lock()
            decision = router.keyUp(keyCode: keyCode)
            lock.unlock()

        default:
            return Unmanaged.passUnretained(event)
        }
        apply(decision.effects)
        return decision.consume ? nil : Unmanaged.passUnretained(event)
    }

    private var currentKey: HotkeyKey {
        lock.lock()
        defer { lock.unlock() }
        return router.key
    }

    private func apply(_ fx: HotkeyProcessor.Effects) {
        // Timer lifecycle is confined to timerQueue — apply() runs on the tap
        // thread AND the timer queue, and unsynchronized DispatchSourceTimer
        // mutation is a crash (audit L17).
        if fx.disarmTimer || fx.armTimer != nil {
            let delay = fx.armTimer
            timerQueue.async { [weak self] in
                guard let self else { return }
                self.doubleTapTimer?.cancel()
                self.doubleTapTimer = nil
                guard let delay else { return }
                let timer = DispatchSource.makeTimerSource(queue: self.timerQueue)
                timer.schedule(deadline: .now() + delay)
                timer.setEventHandler { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    let fx = self.router.doubleTapTimeout(at: ProcessInfo.processInfo.systemUptime)
                    self.lock.unlock()
                    self.apply(fx)
                }
                timer.resume()
                self.doubleTapTimer = timer
            }
        }
        for intent in fx.intents {
            onIntent?(intent, fx.press)
        }
    }

    // MARK: - Tap revival

    /// After re-enabling the tap, reconcile the grammar with the keyboard as it
    /// physically is — a key-up that happened while the tap was off never
    /// reached us.
    private func resyncKeyState() {
        let key = currentKey
        // Read outside the lock: it is a round-trip to the window server.
        let physicallyDown = Self.isPhysicallyDown(key)
        lock.lock()
        guard router.key == key else { lock.unlock(); return } // re-keyed meanwhile
        let wasHeld = router.keyIsDown
        let fx = router.resync(keyPhysicallyDown: physicallyDown, at: ProcessInfo.processInfo.systemUptime)
        let released = wasHeld && !router.keyIsDown
        lock.unlock()
        if released {
            Log.hotkey.warning("EventTapEngine: \(key.rawValue, privacy: .public) released while the tap was off — synthesized key-up")
        }
        apply(fx)
    }

    /// The HID-level state, which our session tap's consumption never touches.
    /// Either source saying "down" counts as down: a false "up" would cut off a
    /// live hold mid-sentence, a false "down" merely waits for the real release.
    private static func isPhysicallyDown(_ key: HotkeyKey) -> Bool {
        if CGEventSource.keyState(.hidSystemState, key: CGKeyCode(key.keyCode)) { return true }
        return key.isDown(in: CGEventSource.flagsState(.hidSystemState))
    }

    // MARK: - Health polling

    private func startHealthTimer() {
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        // Leeway: a dispatch timer's defaults to none, and this one runs for
        // the life of the app — let the system coalesce its wakeups.
        timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // Read AND re-enable under the lock. Reading the port, releasing,
            // then enabling let a poll already past the read revive a tap that
            // `stop()` had just disabled and whose run loop it had already
            // stopped — leaving an enabled tap with nothing servicing it, so
            // the window server blocks on every keystroke until macOS times it
            // out. `cancel()` does not interrupt a handler that is mid-flight,
            // so only the lock closes that window.
            //
            // Holding it across the window-server round trip is affordable
            // precisely here: in the healthy case this is one cheap
            // `tapIsEnabled` query every 5s, and `tapEnable` only runs when
            // the tap is already dead, when no callback can be waiting on the
            // lock anyway.
            let revived = self.lock.withLock { () -> Bool in
                guard let tapPort = self._tapPort, !CGEvent.tapIsEnabled(tap: tapPort) else { return false }
                CGEvent.tapEnable(tap: tapPort, enable: true)
                return true
            }
            guard revived else { return }
            Log.hotkey.warning("EventTapEngine: health poll found tap disabled — re-enabled")
            self.resyncKeyState() // takes the lock itself, so never inside it
            self.onTapRevived?()
        }
        timer.resume()
        healthTimer = timer
    }
}
