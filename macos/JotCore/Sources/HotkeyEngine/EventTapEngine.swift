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

    public var state: State { lock.withLock { _state } }
    private var _state: State = .stopped

    /// A callback can already be in the owner's AsyncStream when access
    /// is revoked. Check its generation at consumption, even after restart.
    public struct PendingIntent: Sendable {
        public let intent: HotkeyIntent
        public let press: Int
        fileprivate let generation: UInt64
    }

    public var onIntent: (@Sendable (PendingIntent) -> Void)? {
        get { lock.withLock { _onIntent } }
        set { lock.withLock { _onIntent = newValue } }
    }
    private var _onIntent: (@Sendable (PendingIntent) -> Void)?

    public func accepts(_ pending: PendingIntent) -> Bool {
        lock.withLock { _state == .running && _generation == pending.generation }
    }

    private let lock = NSLock()
    /// Every consume/pass decision lives here (pure, tested); guarded by `lock`.
    private var router: HotkeyRouter
    private var pendingEffects: [HotkeyProcessor.Effects] = []
    private var draining = false

    private var _starting: DispatchSemaphore?
    private var _tapPort: CFMachPort?
    private var _runLoop: CFRunLoop?
    /// Bumped on every `start()` / `stop()` so a racing thread startup or timer
    /// registration from an older generation stands down cleanly.
    private var _generation: UInt64 = 0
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
        route { .init(consume: false, effects: $0.setKey(newKey, at: ProcessInfo.processInfo.systemUptime)) }
    }

    public func setDoubleTapLockEnabled(_ enabled: Bool) {
        lock.withLock { router.doubleTapLockEnabled = enabled }
    }

    /// The coordinator refused `press`'s .begin — the grammar's session is phantom.
    public func resetGrammar(press: Int) {
        lock.withLock { router.resetGrammar(press: press) }
    }

    /// Change Esc ownership and retire a lock in one tap transaction.
    public func updateSession(cancelPress: Int?, endedPress: Int?) {
        route { router in
            router.externalPress = cancelPress
            guard let endedPress else { return .pass }
            return .init(consume: false, effects: router.sessionEnded(press: endedPress))
        }
    }

    /// Starts the tap. Returns false (state == .permissionDenied) without Accessibility trust.
    /// Safe to call again after the user grants Accessibility (onboarding flow).
    @discardableResult
    public func start() -> Bool {
        start(launch: { generation in
            let thread = Thread { [weak self] in
                self?.threadMain(generation: generation)
            }
            thread.name = "com.ammaar.jot.eventtap"
            thread.qualityOfService = .userInteractive
            thread.start()
        }, wait: { _ = $0.wait(timeout: .now() + 2) })
    }

    // Foundation Thread.start and DispatchSemaphore.wait(timeout:), Apple,
    // 2026-12-31. Waiting can end before the worker even starts. Resolve the
    // race with publication under the same gate as the run-loop handles.
    func start(launch: (UInt64) -> Void, wait: (DispatchSemaphore) -> Void,
               monitor: ((UInt64) -> Void)? = nil) -> Bool {
        let ready = DispatchSemaphore(value: 0)
        let startGeneration: UInt64? = lock.withLock {
            guard _starting == nil, _state != .running else { return nil }
            _generation &+= 1
            _starting = ready
            _state = .stopped
            return _generation
        }
        guard let generation = startGeneration else { return state == .running }
        launch(generation)
        wait(ready)
        let running = lock.withLock {
            guard _generation == generation else { return false }
            if _starting != nil {
                _generation &+= 1
                _starting = nil
            }
            return _state == .running
        }
        if running { (monitor ?? startHealthTimer)(generation) }
        return running
    }

    @discardableResult
    func completeStart(generation: UInt64, attach: () -> Bool) -> Bool {
        lock.withLock {
            guard _generation == generation, let ready = _starting else { return false }
            _state = attach() ? .running : .permissionDenied
            _starting = nil
            ready.signal()
            return _state == .running
        }
    }

    public func stop() {
        let (runLoop, tapPort): (CFRunLoop?, CFMachPort?) = lock.withLock {
            _generation &+= 1
            _starting?.signal()
            _starting = nil
            let handles = (_runLoop, _tapPort)
            _tapPort = nil
            _runLoop = nil
            _state = .stopped
            router.retire()
            pendingEffects.removeAll()
            draining = false
            // Enqueue cancellation before a restart can install new timers.
            // Never wait on timerQueue from an intent callback on that queue.
            timerQueue.async { [weak self] in
                guard let self else { return }
                self.doubleTapTimer?.cancel()
                self.doubleTapTimer = nil
                self.healthTimer?.cancel()
                self.healthTimer = nil
            }
            return handles
        }
        // Invalidation removes the source even if the worker has yet to
        // enter CFRunLoopRun (Apple CFMachPortInvalidate, 2026-12-31).
        if let tapPort {
            CGEvent.tapEnable(tap: tapPort, enable: false)
            CFMachPortInvalidate(tapPort)
        }
        if let runLoop { CFRunLoopStop(runLoop) }
    }

    // MARK: - Tap thread

    private final class CallbackContext {
        let engine: EventTapEngine
        let generation: UInt64

        init(_ engine: EventTapEngine, generation: UInt64) {
            self.engine = engine
            self.generation = generation
        }
    }

    private func threadMain(generation: UInt64) {
        // keyUp only so the release of a key we swallowed (Esc, a locking Space)
        // is swallowed with it; every other key-up passes straight through.
        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)

        guard lock.withLock({ _generation == generation && _starting != nil }) else { return }
        // CGEvent.tapCreate calls back on its source's run loop. Keep the
        // generation alive through invalidation (Apple, 2026-12-31).
        let context = CallbackContext(self, generation: generation)
        defer { withExtendedLifetime(context) {} }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let owner = Unmanaged<CallbackContext>.fromOpaque(userInfo).takeUnretainedValue()
                return owner.engine.handle(type: type, event: event, generation: owner.generation)
            },
            userInfo: Unmanaged.passUnretained(context).toOpaque()
        ) else {
            Log.hotkey.error("EventTapEngine: tap creation failed — Accessibility not granted")
            completeStart(generation: generation) { false }
            return
        }

        defer { CFMachPortInvalidate(tap) }
        guard let currentRunLoop = CFRunLoopGetCurrent(),
              let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            completeStart(generation: generation) { false }
            return
        }
        let shouldRun = completeStart(generation: generation) {
            CFRunLoopAddSource(currentRunLoop, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            _tapPort = tap
            _runLoop = currentRunLoop
            return true
        }
        guard shouldRun else { return }
        Log.hotkey.info("EventTapEngine: tap running (key=\(self.currentKey.rawValue, privacy: .public))")
        CFRunLoopRun()
        Log.hotkey.info("EventTapEngine: run loop exited")
    }

    // MARK: - Event classification (tap thread)

    private func handle(type: CGEventType, event: CGEvent, generation: UInt64) -> Unmanaged<CGEvent>? {
        // Tap health: the OS silently disables taps that are slow or during login events.
        // Check and re-enable atomically under `lock` so `stop()` can never race
        // us and leave an enabled tap with an exiting run loop.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let revived = lock.withLock { () -> Bool in
                guard _generation == generation, let tapPort = _tapPort else { return false }
                CGEvent.tapEnable(tap: tapPort, enable: true)
                return true
            }
            if revived {
                Log.hotkey.warning("EventTapEngine: tap disabled by \(type == .tapDisabledByTimeout ? "timeout" : "user input", privacy: .public) — re-enabled")
                resyncKeyState(generation: generation)
            }
            return Unmanaged.passUnretained(event)
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let now = ProcessInfo.processInfo.systemUptime

        let decision: HotkeyRouter.Decision
        switch type {
        case .flagsChanged:
            decision = flagsChanged(keyCode: keyCode, flags: event.flags, at: now, generation: generation)

        case .keyDown:
            // Our own synthetic events (the InsertionEngine's ⌘V) are tagged with a
            // magic userData value and must never feed the grammar.
            guard event.getIntegerValueField(.eventSourceUserData) != SyntheticEventTag.magic else {
                return Unmanaged.passUnretained(event)
            }
            let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            decision = keyDown(keyCode: keyCode, flags: event.flags, isAutorepeat: isAutorepeat, at: now, generation: generation)

        case .keyUp:
            guard event.getIntegerValueField(.eventSourceUserData) != SyntheticEventTag.magic else {
                return Unmanaged.passUnretained(event)
            }
            decision = route(generation: generation) { $0.keyUp(keyCode: keyCode) }

        default:
            return Unmanaged.passUnretained(event)
        }
        return decision.consume ? nil : Unmanaged.passUnretained(event)
    }

    func flagsChanged(keyCode: Int64, flags: CGEventFlags, at now: TimeInterval, generation: UInt64? = nil) -> HotkeyRouter.Decision {
        route(generation: generation) { $0.flagsChanged(keyCode: keyCode, flags: flags, at: now) }
    }

    func keyDown(keyCode: Int64, flags: CGEventFlags, isAutorepeat: Bool, at now: TimeInterval,
                 generation: UInt64? = nil) -> HotkeyRouter.Decision {
        route(generation: generation) { $0.keyDown(keyCode: keyCode, flags: flags, isAutorepeat: isAutorepeat, at: now) }
    }

    // Reserve delivery order with the mutation. Only the first producer
    // drains, so even a reentrant settings change cannot overtake the press.
    // The usual single producer delivers immediately on its own thread.
    @discardableResult
    private func route(generation: UInt64? = nil,
                       _ classify: (inout HotkeyRouter) -> HotkeyRouter.Decision) -> HotkeyRouter.Decision {
        var drain: UInt64?
        let decision: HotkeyRouter.Decision = lock.withLock {
            if let generation, generation != _generation || _state != .running { return .pass }
            let decision = classify(&router)
            let fx = decision.effects
            if !fx.intents.isEmpty || fx.disarmTimer || fx.armTimer != nil {
                pendingEffects.append(fx)
                if !draining {
                    drain = _generation
                    draining = true
                }
            }
            return decision
        }
        if let drain {
            while let fx = takeNextEffect(generation: drain) { apply(fx, generation: drain) }
        }
        return decision
    }

    private func takeNextEffect(generation: UInt64) -> HotkeyProcessor.Effects? {
        lock.withLock {
            guard _generation == generation else { return nil }
            guard !pendingEffects.isEmpty else { draining = false; return nil }
            return pendingEffects.removeFirst()
        }
    }

    private var currentKey: HotkeyKey {
        lock.withLock { router.key }
    }

    private func apply(_ fx: HotkeyProcessor.Effects, generation: UInt64) {
        // Timer lifecycle is confined to timerQueue — apply() runs on the tap
        // thread AND the timer queue, and unsynchronized DispatchSourceTimer
        // mutation is a crash (audit L17).
        if fx.disarmTimer || fx.armTimer != nil {
            let delay = fx.armTimer
            timerQueue.async { [weak self] in
                guard let self, self.lock.withLock({ self._generation == generation }) else { return }
                self.doubleTapTimer?.cancel()
                self.doubleTapTimer = nil
                guard let delay else { return }
                let timer = DispatchSource.makeTimerSource(queue: self.timerQueue)
                timer.schedule(deadline: .now() + delay)
                timer.setEventHandler { [weak self] in
                    guard let self else { return }
                    self.expireTimer(fx, generation: generation, at: ProcessInfo.processInfo.systemUptime)
                }
                timer.resume()
                self.doubleTapTimer = timer
            }
        }
        let handler = lock.withLock { _generation == generation ? _onIntent : nil }
        for intent in fx.intents {
            handler?(PendingIntent(intent: intent, press: fx.press, generation: generation))
        }
    }

    func expireTimer(_ timer: HotkeyProcessor.Effects, generation: UInt64, at now: TimeInterval) {
        route(generation: generation) { router in
            .init(consume: false, effects: router.doubleTapTimeout(armedBy: timer, at: now))
        }
    }

    // MARK: - Tap revival

    /// After re-enabling the tap, reconcile the grammar with the keyboard as it
    /// physically is — a key-up that happened while the tap was off never
    /// reached us.
    private func resyncKeyState(generation: UInt64) {
        guard let key = lock.withLock({ _generation == generation && _state == .running ? router.key : nil }) else { return }
        // Read outside the lock: it is a round-trip to the window server.
        let physicallyDown = Self.isPhysicallyDown(key)
        var released = false
        route(generation: generation) { router in
            guard router.key == key else { return .pass } // re-keyed meanwhile
            let wasHeld = router.keyIsDown
            let fx = router.resync(keyPhysicallyDown: physicallyDown, at: ProcessInfo.processInfo.systemUptime)
            released = wasHeld && !router.keyIsDown
            return .init(consume: false, effects: fx)
        }
        if released {
            Log.hotkey.warning("EventTapEngine: \(key.rawValue, privacy: .public) released while the tap was off — synthesized key-up")
        }
    }

    /// The HID-level state, which our session tap's consumption never touches.
    /// Either source saying "down" counts as down: a false "up" would cut off a
    /// live hold mid-sentence, a false "down" merely waits for the real release.
    private static func isPhysicallyDown(_ key: HotkeyKey) -> Bool {
        if CGEventSource.keyState(.hidSystemState, key: CGKeyCode(key.keyCode)) { return true }
        return key.isDown(in: CGEventSource.flagsState(.hidSystemState))
    }

    // MARK: - Health polling

    private func startHealthTimer(generation: UInt64) {
        timerQueue.async { [weak self] in
            guard let self else { return }
            guard self.lock.withLock({ self._generation == generation && self._state == .running }) else { return }
            self.healthTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: self.timerQueue)
            // Leeway: a dispatch timer's defaults to none, and this one runs for
            // the life of the app — let the system coalesce its wakeups.
            timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .seconds(1))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let revived = self.lock.withLock { () -> Bool in
                    guard self._generation == generation,
                          let tapPort = self._tapPort, !CGEvent.tapIsEnabled(tap: tapPort) else { return false }
                    CGEvent.tapEnable(tap: tapPort, enable: true)
                    return true
                }
                guard revived else { return }
                Log.hotkey.warning("EventTapEngine: health poll found tap disabled — re-enabled")
                self.resyncKeyState(generation: generation) // takes the lock itself, so never inside it
            }
            self.healthTimer = timer
            timer.resume()
        }
    }
}
