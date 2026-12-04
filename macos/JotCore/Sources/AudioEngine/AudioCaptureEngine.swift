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

// `@preconcurrency`: AVFAudio predates `Sendable`, so `AVAudioPCMBuffer` is
// unmarked even though the tap hands each buffer to the write queue exactly
// once and never looks at it again. That hand-off is sound and unexpressible,
// and the alternative is an unsafe opt-out at every tap callback.
@preconcurrency import AVFoundation
import Accelerate
import CoreAudio
import Foundation

/// The crash-safe recorder.
///
/// Invariants (docs/design/product-reliability.md — never-lose-words):
///  - CAF/LPCM written incrementally from the first buffer; a `kill -9` at any
///    moment leaves a playable file (CAF needs no header finalization).
///  - Device policy: record on the system default input. Pinning via
///    kAudioOutputUnitProperty_CurrentDevice or AUAudioUnit.setDeviceID leaves the
///    engine "running" with a dead tap (probed on macOS 26 — zero frames both
///    routes), so mid-session device changes are handled by rebuild + gap marker
///    instead (Wispr behavior). True pinning is a v1.x investigation (raw AUHAL).
///  - Zero frames captured is a detectable error state, never an empty transcript.
///
/// Threading: the AVAudioEngine, its tap, its configuration observer and the
/// CAF writer are only ever mutated on `queue` — start, prewarm, config-change
/// rebuilds and stop's teardown all run there. A rebuild and a stop are
/// therefore serialized by construction rather than by a flag read at the right
/// moment; that race once left a rebuilt engine (and the mic indicator) running
/// after the session had ended.
/// `@unchecked` and not a checked conformance: the synchronization above is
/// manual by necessity. The tap closure runs on a real-time audio thread, where
/// it can neither await nor contend with an actor, so the state it touches sits
/// behind `stateLock` and the write queue rather than inside an actor or a
/// `Mutex`-wrapped struct. Swift cannot verify that discipline; the compiler is
/// being told what the class already guarantees, and nothing here changes how
/// it runs. Every new mutable property must go through `withStateLock` or be
/// confined to `queue`, or that guarantee quietly stops being true.
public final class AudioCaptureEngine: AudioCapturing, @unchecked Sendable {
    // Assigned on main — `captureTrailingSpeech` reassigns onLevel mid-session —
    // and read on the tap thread and the write queue, so every access goes
    // through stateLock. A getter hands back a copy, and callers invoke that
    // copy outside the lock: a callback that takes the lock must not deadlock.
    public var onLevel: (@Sendable (Float) -> Void)? {
        get { withStateLock { levelCallback } }
        set { withStateLock { levelCallback = newValue } }
    }
    public var onDeviceChange: (@Sendable (String) -> Void)? {
        get { withStateLock { deviceChangeCallback } }
        set { withStateLock { deviceChangeCallback = newValue } }
    }
    public var onWriteFailure: (@Sendable () -> Void)? {
        get { withStateLock { writeFailureCallback } }
        set { withStateLock { writeFailureCallback = newValue } }
    }
    public var onEngineDied: (@Sendable (String) -> Void)? {
        get { withStateLock { engineDiedCallback } }
        set { withStateLock { engineDiedCallback = newValue } }
    }
    private var levelCallback: (@Sendable (Float) -> Void)?
    private var deviceChangeCallback: (@Sendable (String) -> Void)?
    private var writeFailureCallback: (@Sendable () -> Void)?
    private var engineDiedCallback: (@Sendable (String) -> Void)?

    /// Set once per session in `start`, cleared by stop(); under stateLock. Never
    /// reassigned mid-session — see the note on `AudioCapturing.start`.
    private var pcmSink: (@Sendable (Data) -> Void)?
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true
    )!

    /// Write queue only. There is deliberately no `converter` beside it: each tap
    /// closure captures the converter built for ITS hardware format, so a buffer
    /// still queued when the engine goes away (stop, or a rebuild onto a new
    /// device) converts with the right one instead of finding nil and vanishing.
    private var engine: AVAudioEngine?
    /// A graph built and prepared ahead of the key press, NOT started — no audio
    /// flows and no mic indicator until start(). Building it costs 75–135ms on a
    /// Bluetooth route (measured), which is exactly the window where the first
    /// words are lost, so it must never happen on the critical path.
    private var prewarmedDevice: AudioDeviceID?
    private var isPrewarmed = false
    /// Parked while stop() waits for the HAL's in-flight buffer to land.
    /// Both under stateLock; `tailWaiter` is non-nil exactly while `tail` is parked.
    private var tailWaiter: CheckedContinuation<Void, Never>?
    private var tail = TailDrainTracker()
    private var writer: CAFWriter?
    /// The default input at session start — used to DETECT changes, never to pin.
    private var sessionDevice: AudioDeviceID?
    private var configObserver: NSObjectProtocol?

    private let queue = DispatchQueue(label: "com.ammaar.jot.audio.write", qos: .userInitiated)
    private let stateLock = NSLock()
    private var framesWritten: Int64 = 0
    /// Raised by stop() before it awaits anything; a rebuild that sees it stands
    /// down. Distinct from `stopped`, which must stay false until every queued
    /// buffer has been written — that is what the tail drain is for.
    private var stopping = false
    private var stopped = false
    private var startedAt: Date?
    private var gapMarkers: [Double] = []
    /// Circuit breaker: a config-change storm must never eat a session
    /// (the M2 field bug: rebuild → notification → rebuild, zero frames captured).
    private var rebuildCount = 0
    private let maxRebuildsPerSession = 5
    /// F22: sustained write failures (disk full) surface instead of silently
    /// eating audio while the level meter keeps dancing.
    private var consecutiveWriteFailures = 0
    private var writeFailureReported = false
    /// How much sustained failure ends the session.
    ///
    /// Expressed in SECONDS, because the buffer count it used to be written as
    /// was calibrated against a buffer rate the engine does not have: 15
    /// buffers was commented as "~0.3s" on the assumption of ~47 Hz, but
    /// `installTap`'s 1024-frame request is clamped and buffers really arrive
    /// at ~10 Hz (see the note in `buildEngine`), making it ~1.5s — five times
    /// the intended patience while audio was being dropped.
    static let writeFailureGrace: TimeInterval = 0.3
    /// The same grace as a buffer count, derived rather than guessed.
    static var writeFailureBufferThreshold: Int {
        max(2, Int((writeFailureGrace * expectedBuffersPerSecond).rounded()))
    }
    /// What `installTap` actually delivers, per the latency audit.
    static let expectedBuffersPerSecond: Double = 10

    // Level metering (throttled to ~30Hz)
    private var levelAccumulator: Float = 0
    private var levelSampleCount = 0
    private var peakLevel: Float = 0
    /// The authoritative peak: computed on the WRITE queue from the converted
    /// buffer, which is 16kHz mono Int16 by construction. No hardware change, no
    /// voice-processing format, and no aggregate device can ever blind it — which
    /// is what makes the tap-path metering failure survivable rather than fatal.
    private var writtenPeakLevel: Float = 0
    private var meteringDidRun = false
    private var meteringBlindReported = false
    private var writtenPeakDidRun = false
    /// Phase 0 instrumentation: engine.start() returning is NOT when audio starts
    /// flowing. The gap between them is where the first words go, and on a
    /// Bluetooth route it is a different order of magnitude than on the built-in
    /// mic — which is why any watchdog built on it must be per-transport.
    private var startedClock: DispatchTime?
    private var firstBufferLogged = false
    /// F21 watchdog, under stateLock: every engine start bumps the generation and
    /// the tap records the generation it delivered under, so "no buffer since
    /// THIS start" is one comparison (`FirstBufferWatchdog`).
    private var startGeneration: UInt64 = 0
    private var deliveredGeneration: UInt64 = 0
    private var watchdogRestarts = 0
    /// Write queue only: the hardware rate the current graph's tap was installed
    /// at — what a warm start must still match (`WarmGraphCheck`).
    private var builtSampleRate: Double?

    public init() {}

    // MARK: - Lifecycle

    /// Build + prepare the capture graph during idle so the key press only pays
    /// engine.start(). Safe to call repeatedly; cheap when already warm.
    public func prewarm() {
        // Called off-main (WarmEnginePool's utility task), so waiting on the
        // queue here costs nothing anyone can see.
        queue.sync {
            guard !isPrewarmed else { return }
            // Read BEFORE building. The graph binds to whatever was default when
            // inputNode was touched; reading afterwards could stamp an old-route
            // graph with the new route's id, pass start()'s match check, and
            // record the first dictation on new AirPods from the wrong mic.
            let device = AudioDeviceQuery.defaultInputDevice()
            do {
                try buildEngine(reason: "prewarm", start: false)
                // The route moved mid-build (75–135ms on Bluetooth): which device
                // the graph caught is unknowable, so it is worth nothing.
                guard AudioDeviceQuery.defaultInputDevice() == device else {
                    Log.audio.info("prewarm discarded: the default input changed while the graph was being built")
                    tearDownEngine()
                    return
                }
                isPrewarmed = true
                prewarmedDevice = device
            } catch {
                // Prewarm is an optimization, never a failure mode — the session's
                // own start() will build fresh and report any real problem.
                Log.audio.info("prewarm skipped: \(String(describing: error), privacy: .public)")
                tearDownEngine()
            }
        }
    }

    public func start(writingTo url: URL, pcmSink pcmSink0: (@Sendable (Data) -> Void)?) throws {
        let startClock = DispatchTime.now()
        defer {
            let ms = Double(DispatchTime.now().uptimeNanoseconds - startClock.uptimeNanoseconds) / 1_000_000
            // Engine-start cost is the gap where speech can be lost — never a
            // mystery: Bluetooth routes cost far more than the built-in mic.
            Log.audio.info("capture start: \(ms, format: .fixed(precision: 1))ms on \(AudioInputDevices.currentDefaultName() ?? "unknown", privacy: .public)")
        }
        stateLock.lock()
        pcmSink = pcmSink0
        framesWritten = 0
        stopping = false
        stopped = false
        gapMarkers = []
        startedAt = Date()
        peakLevel = 0
        writtenPeakLevel = 0
        meteringDidRun = false
        writtenPeakDidRun = false
        firstBufferLogged = false
        startedClock = startClock
        watchdogRestarts = 0
        stateLock.unlock()

        // The queue is idle at key-down (no observer exists yet, so no rebuild
        // can be pending): this is a hop, not a wait, and the warm path still
        // pays only engine.start().
        try queue.sync {
            writer = try CAFWriter(url: url, format: targetFormat)
            sessionDevice = AudioDeviceQuery.defaultInputDevice()
            rebuildCount = 0
            // Reuse the prepared graph unless the input device — or its format —
            // moved under us while it sat idle.
            if isPrewarmed, let engine {
                let currentRate = sessionDevice.flatMap(AudioDeviceQuery.nominalSampleRate(of:))
                if WarmGraphCheck.isReusable(
                    prewarmedDevice: prewarmedDevice,
                    sessionDevice: sessionDevice,
                    builtSampleRate: builtSampleRate,
                    currentSampleRate: currentRate
                ) {
                    isPrewarmed = false
                    do {
                        try engine.start()
                        observeConfigurationChanges(of: engine)
                        armFirstBufferWatchdog()
                        Log.audio.info("AudioCaptureEngine: engine running (warm start)")
                        return
                    } catch {
                        Log.audio.info("warm start failed — rebuilding: \(String(describing: error), privacy: .public)")
                        tearDownEngine()
                    }
                } else {
                    Log.audio.info("warm graph stale (built at \(Int(self.builtSampleRate ?? 0))Hz, mic now \(Int(currentRate ?? 0))Hz, or device moved) — building fresh")
                    tearDownEngine()
                }
            }
            isPrewarmed = false
            try buildEngine(reason: "start", start: true)
        }
    }

    public func stop() async -> AudioCaptureResult {
        // Raised before the first await: from here on, a config-change rebuild
        // that reaches the write queue stands down instead of opening an engine
        // nobody will ever stop. The mark is the newest buffer the tap has
        // already handed over — the in-flight one is whatever comes after it.
        let (alreadyStopping, tailMark) = withStateLock { () -> (Bool, UInt64) in
            let was = stopping
            stopping = true
            return (was, tail.mark)
        }

        if !alreadyStopping {
            // Read on the queue: a rebuild in flight finishes (or stands down)
            // first, so this sees the engine that is really there.
            let running = await onWriteQueue { self.engine?.isRunning == true }
            // The tap only ever delivers WHOLE buffers (~104ms on this hardware),
            // so tearing the engine down here discarded everything the HAL had
            // accumulated since the last callback — measurably the tail of the
            // user's last word, on every single recording (never-lose-words).
            // Wait for the in-flight buffer to LAND: a signal, not a sleep,
            // capped so a dead engine can never stall finalize.
            if running {
                let before = withStateLock { framesWritten }
                await awaitTailBuffer(after: tailMark, timeoutSeconds: 0.16)
                let recovered = withStateLock { framesWritten } - before
                if recovered > 0 {
                    Log.audio.info("tail drained: +\(Double(recovered) / self.targetFormat.sampleRate * 1000, format: .fixed(precision: 0))ms of speech that used to be discarded")
                }
            }
            // The order is the fix. (1) Stop the flow: tap and observer removed,
            // engine stopped, so no NEW buffer is delivered after this block.
            await onWriteQueue { self.stopEngine() }
            // (2) Separate block, on purpose: anything the tap enqueued before or
            // during (1) is ahead of it on the serial queue, and converts and
            // writes with its own converter. Only then refuse further buffers,
            // let the engine go and close the file. Refusing first is what once
            // made this barrier a no-op for the tail it was meant to save.
            await onWriteQueue {
                self.withStateLock { self.stopped = true; self.pcmSink = nil }
                self.releaseEngine()
                self.writer?.close()
                self.writer = nil
            }
        }

        let (frames, gaps, peak, writtenPeak, metered, written) = withStateLock {
            (framesWritten, gapMarkers, peakLevel, writtenPeakLevel, meteringDidRun, writtenPeakDidRun)
        }
        // Migration evidence: gate on the tap peak, log both, flip only when real
        // sessions say they agree. The 16kHz resample drops everything above 8kHz
        // so they should track closely — but "should" is not how you move a
        // threshold that discards recordings.
        if metered, written {
            Log.audio.info("peak tap=\(peak, format: .fixed(precision: 3)) written=\(writtenPeak, format: .fixed(precision: 3)) delta=\(writtenPeak - peak, format: .fixed(precision: 3))")
        }
        // Tap metering blind (a format we could not read) but audio on disk: the
        // written peak IS the measurement. Only with neither is loudness unknown.
        let effectivePeak = metered ? peak : writtenPeak
        return AudioCaptureResult(
            framesWritten: frames,
            durationSeconds: Double(frames) / targetFormat.sampleRate,
            gapMarkers: gaps,
            peakLevel: effectivePeak,
            writtenPeakLevel: writtenPeak,
            peakIsTrustworthy: metered || written
        )
    }

    /// Resolves when a buffer stamped after `mark` lands, or when the cap expires
    /// — whichever comes first. Buffers that were merely queued at key-up do not
    /// count (`TailDrainTracker`). Never resumes twice: the continuation is
    /// cleared under the lock before it is resumed.
    private func awaitTailBuffer(after mark: UInt64, timeoutSeconds: Double) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            stateLock.lock()
            guard !stopped, tailWaiter == nil, tail.park(after: mark) else {
                stateLock.unlock()
                continuation.resume()
                return
            }
            tailWaiter = continuation
            stateLock.unlock()
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                self?.resumeTailWaiter()
            }
        }
    }

    /// NSLock cannot be locked across a suspension point; every async caller
    /// goes through this synchronous critical section instead.
    private func withStateLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    /// The async counterpart of `queue.sync {}`: waits its turn on the write
    /// queue without blocking a cooperative thread — and the turn can come after
    /// a rebuild that takes 0.3–2s on a Bluetooth route.
    private func onWriteQueue<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            queue.async { continuation.resume(returning: body()) }
        }
    }

    /// Unconditional: the cap expired or the engine is going away.
    private func resumeTailWaiter() {
        stateLock.lock()
        let waiter = tailWaiter
        tailWaiter = nil
        tail.unpark()
        stateLock.unlock()
        waiter?.resume()
    }

    /// Write queue: buffer `stamp` is done, written or not. Wakes stop() only if
    /// this is the buffer it is waiting for.
    private func landTailBuffer(_ stamp: UInt64) {
        stateLock.lock()
        let waiter = tail.land(stamp) ? tailWaiter : nil
        if waiter != nil { tailWaiter = nil }
        stateLock.unlock()
        waiter?.resume()
    }

    // MARK: - Engine plumbing

    /// Write queue only. `standDownIfStopping` is for config-change rebuilds:
    /// stop() can begin while the graph is being built (75–135ms on Bluetooth).
    private func buildEngine(reason: String, start shouldStart: Bool, standDownIfStopping: Bool = false) throws {
        dispatchPrecondition(condition: .onQueue(queue))
        let t0 = DispatchTime.now()
        func ms(_ from: DispatchTime) -> Double {
            Double(DispatchTime.now().uptimeNanoseconds - from.uptimeNanoseconds) / 1_000_000
        }
        tearDownEngine()

        let engine = AVAudioEngine()
        let input = engine.inputNode

        // Tap at the hardware format; conversion to 16k mono happens on our queue.
        let hwFormat = input.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw CaptureError.noInputDevice
        }
        let converter = AVAudioConverter(from: hwFormat, to: targetFormat)
        guard let converter else { throw CaptureError.converterUnavailable }
        builtSampleRate = hwFormat.sampleRate

        // NOTE: bufferSize is a REQUEST, and AVAudioNode documents the supported
        // range as [100, 400]ms — 1024 frames is silently clamped, so buffers
        // really arrive at ~10Hz, not the ~47Hz this comment used to claim
        // (docs/design/latency-audit-2026-08-19.md:53). Every threshold that
        // watches this stream has ~100ms of resolution, no more.
        let hwRate = hwFormat.sampleRate
        if #available(macOS 27.0, *) {
            // `installTap(onBus:…)` is deprecated in macOS 27 in favour of
            // `installAudioTap(…tapProvider:)`, checked in MacOSX27.2.sdk on
            // 2026-12-04.
            do {
                try input.installAudioTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] readOnlyBuffer, _ in
                    let buffer = AVAudioPCMBuffer(copying: readOnlyBuffer)
                    self?.ingest(buffer, converter: converter, hwRate: hwRate)
                }
            } catch {
                throw CaptureError.engineStart(String(describing: error))
            }
        } else {
            input.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
                self?.ingest(buffer, converter: converter, hwRate: hwRate)
            }
        }
        self.engine = engine

        engine.prepare()
        guard shouldStart else {
            Log.audio.info("AudioCaptureEngine: graph prepared in \(ms(t0), format: .fixed(precision: 1))ms (\(reason, privacy: .public), not started)")
            return
        }
        // stop()'s teardown is queued behind this block and would stop the engine
        // anyway — but there is no reason to light the mic indicator for a
        // session that has already ended.
        if standDownIfStopping, withStateLock({ stopping }) {
            tearDownEngine()
            Log.audio.info("AudioCaptureEngine: \(reason, privacy: .public) abandoned — the session is stopping")
            return
        }
        do {
            try engine.start()
        } catch {
            throw CaptureError.engineStart(String(describing: error))
        }

        observeConfigurationChanges(of: engine)
        armFirstBufferWatchdog()
        Log.audio.info("AudioCaptureEngine: engine running (\(reason, privacy: .public); hw=\(Int(hwFormat.sampleRate))Hz/\(hwFormat.channelCount)ch, device=\(self.sessionDevice.map(String.init) ?? "default", privacy: .public))")
    }

    /// Observe THIS engine only. Rebuilding creates a new engine which posts its
    /// own configuration-change on start — observing all engines (object: nil)
    /// created an infinite rebuild loop that captured zero frames.
    private func observeConfigurationChanges(of engine: AVAudioEngine) {
        dispatchPrecondition(condition: .onQueue(queue))
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
        }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self, weak engine] _ in
            self?.handleConfigurationChange(from: engine)
        }
    }

    /// Stop the flow: once this returns, the tap delivers nothing more. The
    /// engine stays referenced so `releaseEngine` is a separate, later step.
    private func stopEngine() {
        dispatchPrecondition(condition: .onQueue(queue))
        // A stop() parked on the tail must never outlive the engine.
        resumeTailWaiter()
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
    }

    private func releaseEngine() {
        dispatchPrecondition(condition: .onQueue(queue))
        engine = nil
        isPrewarmed = false
        prewarmedDevice = nil
        builtSampleRate = nil
    }

    /// Write queue: called after every successful engine.start() — warm, cold,
    /// config-change rebuild, and the watchdog's own restart.
    private func armFirstBufferWatchdog() {
        dispatchPrecondition(condition: .onQueue(queue))
        let transport = AudioDeviceQuery.transportDescription()
        let deadline = FirstBufferWatchdog.deadline(forTransport: transport)
        let armed = withStateLock { () -> UInt64 in
            startGeneration += 1
            return startGeneration
        }
        queue.asyncAfter(deadline: .now() + deadline) { [weak self] in
            self?.checkFirstBuffer(armed: armed, transport: transport, deadline: deadline)
        }
    }

    private func checkFirstBuffer(armed: UInt64, transport: String, deadline: TimeInterval) {
        dispatchPrecondition(condition: .onQueue(queue))
        let (decision, frames) = withStateLock { () -> (FirstBufferWatchdog.Decision, Int64) in
            let decision = FirstBufferWatchdog.decide(
                stopping: stopping,
                armedGeneration: armed,
                currentGeneration: startGeneration,
                deliveredGeneration: deliveredGeneration,
                restartsSoFar: watchdogRestarts
            )
            if decision == .restart { watchdogRestarts += 1 }
            return (decision, framesWritten)
        }
        switch decision {
        case .fine:
            return
        case .restart:
            // Nothing reached the tap: the engine is "running" on a dead route.
            // Rebuild in place; any audio already on disk stays, and the seam is
            // marked so the meta shows the hole.
            let seam = Double(frames) / targetFormat.sampleRate
            if frames > 0 { withStateLock { gapMarkers.append(seam) } }
            Log.audio.warning("no audio \(Int(deadline * 1000))ms after start on \(transport, privacy: .public) — restarting the mic")
            do {
                try buildEngine(reason: "no-audio watchdog", start: true, standDownIfStopping: true)
            } catch {
                Log.audio.error("AudioCaptureEngine: watchdog restart failed: \(error)")
                onEngineDied?("Mic didn't start")
            }
        case .giveUp:
            // End the session now rather than let the user keep talking into a
            // mic that has produced nothing: the failure surfaces in seconds,
            // not at key-up.
            Log.audio.error("no audio after \(FirstBufferWatchdog.maxRestarts) mic restarts on \(transport, privacy: .public) — giving up")
            onEngineDied?("Mic didn't start")
        }
    }

    private func tearDownEngine() {
        stopEngine()
        releaseEngine()
    }

    /// Arrives on whatever thread AVFoundation posts from, so it reads nothing:
    /// the engine is only ever looked at on the write queue.
    private func handleConfigurationChange(from source: AVAudioEngine?) {
        queue.async { [weak self] in
            self?.respondToConfigurationChange(from: source)
        }
    }

    private func respondToConfigurationChange(from source: AVAudioEngine?) {
        dispatchPrecondition(condition: .onQueue(queue))
        let (isStopping, frames) = withStateLock { (stopping, framesWritten) }
        let newDefault = AudioDeviceQuery.defaultInputDevice()
        // The notification means "the engine stopped because its configuration
        // changed". A running engine (spurious/self-induced notice) or one we
        // already replaced has nothing to rebuild.
        let response = ConfigurationChangeResponse.decide(
            stopping: isStopping,
            fromCurrentEngine: source != nil && source === engine,
            engineRunning: engine?.isRunning == true,
            rebuildsSoFar: rebuildCount,
            maxRebuilds: maxRebuildsPerSession,
            sessionDevice: sessionDevice,
            currentDefault: newDefault
        )
        switch response {
        case .ignore:
            Log.audio.debug("AudioCaptureEngine: config-change ignored (stopping, stale engine, or still running)")
        case .giveUp:
            rebuildCount += 1
            Log.audio.error("AudioCaptureEngine: rebuild circuit breaker tripped (\(self.rebuildCount)) — leaving engine down; captured audio is preserved")
            onEngineDied?("Mic kept reconnecting")
        case .rebuild(let deviceChanged):
            rebuildCount += 1
            let seam = Double(frames) / targetFormat.sampleRate
            // Either way the engine was down from the notice until the rebuild
            // starts, and nothing was recorded in between: the meta must show
            // the hole, not just the device switch that is easy to notice.
            withStateLock { gapMarkers.append(seam) }
            if deviceChanged {
                // Mic switched mid-recording (AirPods connected/died): continue on
                // the new default, keep appending to the same CAF.
                sessionDevice = newDefault
                onDeviceChange?("Mic changed — kept recording")
                Log.audio.warning("AudioCaptureEngine: input device changed at \(seam, format: .fixed(precision: 2))s — continuing on new default")
            } else {
                Log.audio.info("AudioCaptureEngine: config change on same device at \(seam, format: .fixed(precision: 2))s — rebuilding")
            }
            do {
                try buildEngine(reason: "config-change", start: true, standDownIfStopping: true)
            } catch {
                Log.audio.error("AudioCaptureEngine: rebuild failed: \(error)")
                onEngineDied?("Mic disconnected")
            }
        }
    }

    // MARK: - Buffer path (audio thread → write queue)

    /// The one place a converted buffer becomes wire bytes.
    ///
    /// It is a named function rather than two lines at the call site because the
    /// live path's safety check is arithmetic on its output: a stream may only be
    /// promoted to the real transcript when the bytes the socket accepted equal
    /// `framesWritten * 2`. If that identity is wrong, a truncated transcript is
    /// indistinguishable from a complete one, gets written to `rawTranscript`,
    /// and under "Never keep audio" the recording is deleted behind it. So the
    /// arithmetic gets a test, not a comment.
    ///
    /// Returns nil rather than empty `Data` when the buffer is not Int16 — an
    /// empty chunk is a legitimate value that would silently satisfy the check.
    static func pcmBytes(from buffer: AVAudioPCMBuffer) -> Data? {
        guard let channel = buffer.int16ChannelData else { return nil }
        // targetFormat is mono and interleaved, so channel 0 is the whole thing
        // in one contiguous block, and 2 is sizeof(Int16).
        return Data(bytes: channel[0], count: Int(buffer.frameLength) * 2)
    }

    private func ingest(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter, hwRate: Double) {
        logFirstBufferIfNeeded(buffer)
        meterLevel(of: buffer)
        let stamp = withStateLock { () -> UInt64 in
            deliveredGeneration = startGeneration
            return tail.deliver()
        }
        queue.async { [weak self] in
            guard let self, let writer = self.writer else { return }
            self.stateLock.lock()
            let isStopped = self.stopped
            self.stateLock.unlock()
            guard !isStopped else { return }

            let ratio = self.targetFormat.sampleRate / hwRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: self.targetFormat, frameCapacity: capacity) else {
                self.landTailBuffer(stamp)
                return
            }

            var fed = false
            var error: NSError?
            converter.convert(to: out, error: &error) { _, status in
                if fed {
                    status.pointee = .noDataNow
                    return nil
                }
                fed = true
                status.pointee = .haveData
                return buffer
            }
            if let error {
                Log.audio.error("AudioCaptureEngine: convert failed: \(error)")
                self.landTailBuffer(stamp)
                return
            }
            guard out.frameLength > 0 else {
                self.landTailBuffer(stamp)
                return
            }
            self.recordWrittenPeak(out)
            do {
                try writer.write(out)
                self.stateLock.lock()
                self.framesWritten += Int64(out.frameLength)
                self.consecutiveWriteFailures = 0
                let sink = self.pcmSink
                self.stateLock.unlock()
                // A stop() waiting on the tail can finish now — if this is the
                // buffer the HAL was filling at key-up, it is the audio that used
                // to be thrown away.
                self.landTailBuffer(stamp)
                // Strictly last, and never under stateLock. Ahead of the waiter it
                // would add the sink's cost to every finalize; inside the lock it
                // deadlocks the moment the sink touches anything that takes it.
                // `out` is interleaved mono Int16, so channel 0 is one contiguous
                // block and frameLength * 2 is the exact byte count.
                if let sink, let bytes = Self.pcmBytes(from: out) {
                    sink(bytes)
                }
            } catch {
                Log.audio.error("AudioCaptureEngine: CAF write failed: \(error)")
                self.landTailBuffer(stamp)
                self.stateLock.lock()
                self.consecutiveWriteFailures += 1
                // Every failed write is a hole in the recording, whether or not
                // the run is long enough to end the session. Without this, a
                // short burst of failures left a transcript quietly missing a
                // chunk with nothing in meta.json saying so — the opposite of
                // what gap markers exist for.
                self.gapMarkers.append(Double(self.framesWritten) / self.targetFormat.sampleRate)
                let failing = self.consecutiveWriteFailures
                let shouldReport = failing >= Self.writeFailureBufferThreshold && !self.writeFailureReported
                if shouldReport { self.writeFailureReported = true }
                self.stateLock.unlock()
                if shouldReport {
                    Log.audio.error("AudioCaptureEngine: \(failing) consecutive write failures — ending the session (F22)")
                    self.onWriteFailure?()
                }
            }
        }
    }

    /// Drives the waveform, and (for now) the peak the coordinator gates on.
    ///
    /// This used to read `floatChannelData?[0]` and SILENTLY RETURN for anything
    /// else. Since `peakLevel` fed the discard gate, any format that wasn't
    /// Float32 — voice processing above all — would have left the peak at 0 and
    /// destroyed every recording as "silence". It now reads Int16 too and, when
    /// it genuinely cannot read a buffer, says so exactly once instead of
    /// pretending the room was quiet.
    private func meterLevel(of buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0, let rms = Self.meanSquareRoot(of: buffer) else {
            reportMeteringBlind(buffer)
            return
        }
        levelAccumulator += rms
        levelSampleCount += 1
        // Compressive curve: quiet speech lands mid-range instead of hugging the
        // floor, loud speech saturates gracefully — the bars feel ALIVE.
        let averageRMS = levelAccumulator / Float(levelSampleCount)
        let level = AudioLevelCurve.level(fromRMS: averageRMS)
        levelAccumulator = 0
        levelSampleCount = 0
        stateLock.lock()
        peakLevel = max(peakLevel, level)
        meteringDidRun = true
        let callback = levelCallback
        stateLock.unlock()
        callback?(level)
    }

    /// RMS of channel 0, whatever the sample format. Returns nil only when the
    /// buffer exposes neither Float32 nor Int16 channel data.
    static func meanSquareRoot(of buffer: AVAudioPCMBuffer) -> Float? {
        let count = vDSP_Length(buffer.frameLength)
        var rms: Float = 0
        if let floats = buffer.floatChannelData?[0] {
            vDSP_rmsqv(floats, 1, &rms, count)
            return rms
        }
        if let ints = buffer.int16ChannelData?[0] {
            var scratch = [Float](repeating: 0, count: Int(buffer.frameLength))
            vDSP_vflt16(ints, 1, &scratch, 1, count)
            var scale = Float(1.0 / 32_768.0)
            vDSP_vsmul(scratch, 1, &scale, &scratch, 1, count)
            vDSP_rmsqv(scratch, 1, &rms, count)
            return rms
        }
        return nil
    }

    private func reportMeteringBlind(_ buffer: AVAudioPCMBuffer) {
        stateLock.lock()
        let shouldLog = !meteringBlindReported
        meteringBlindReported = true
        stateLock.unlock()
        guard shouldLog else { return }
        Log.audio.error("level metering blind: unreadable buffer format \(buffer.format, privacy: .public) — falling back to the written-peak measurement")
    }

    /// The peak that cannot be blinded: `out` is always `targetFormat`.
    private func recordWrittenPeak(_ out: AVAudioPCMBuffer) {
        guard out.frameLength > 0, let rms = Self.meanSquareRoot(of: out) else { return }
        let level = AudioLevelCurve.level(fromRMS: rms)
        stateLock.lock()
        writtenPeakLevel = max(writtenPeakLevel, level)
        writtenPeakDidRun = true
        stateLock.unlock()
    }

    /// Phase 0: the number that actually matters for capture latency, and the one
    /// any voice-processing watchdog must be calibrated against.
    private func logFirstBufferIfNeeded(_ buffer: AVAudioPCMBuffer) {
        stateLock.lock()
        let shouldLog = !firstBufferLogged
        firstBufferLogged = true
        let startedClock = self.startedClock
        stateLock.unlock()
        guard shouldLog, let startedClock else { return }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - startedClock.uptimeNanoseconds) / 1_000_000
        let format = buffer.format
        Log.audio.info("first buffer: \(ms, format: .fixed(precision: 1))ms after start on \(AudioInputDevices.currentDefaultName() ?? "unknown", privacy: .public) [\(AudioDeviceQuery.transportDescription(), privacy: .public)] — tap \(Int(format.sampleRate))Hz/\(format.channelCount)ch/\(format.commonFormat.rawValue)\(format.isInterleaved ? "/interleaved" : ""), \(buffer.frameLength) frames")
    }

    public enum CaptureError: Error, Equatable {
        case noInputDevice
        case converterUnavailable
        case engineStart(String)
    }
}

// MARK: - CoreAudio device helpers

enum AudioDeviceQuery {
    static func defaultInputDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        )
        return (status == noErr && deviceID != 0) ? deviceID : nil
    }

    /// How the default input is attached — built-in, Bluetooth, USB, aggregate.
    /// Logged because it is the single biggest predictor of capture-start latency
    /// (a Bluetooth HFP renegotiation is an order of magnitude slower than the
    /// built-in mic), so any deadline built on first-buffer timing must be a
    /// function of this, never a constant.
    static func transportDescription() -> String {
        guard let device = defaultInputDevice() else { return "no-device" }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else {
            return "unknown"
        }
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: return "built-in"
        case kAudioDeviceTransportTypeBluetooth: return "bluetooth"
        case kAudioDeviceTransportTypeBluetoothLE: return "bluetooth-le"
        case kAudioDeviceTransportTypeUSB: return "usb"
        case kAudioDeviceTransportTypeAggregate: return "aggregate"
        case kAudioDeviceTransportTypeVirtual: return "virtual"
        case kAudioDeviceTransportTypeContinuityCaptureWired,
             kAudioDeviceTransportTypeContinuityCaptureWireless: return "continuity"
        case kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI: return "display"
        case kAudioDeviceTransportTypeThunderbolt: return "thunderbolt"
        case kAudioDeviceTransportTypeAirPlay: return "airplay"
        default: return "other"
        }
    }

    /// The device's current nominal sample rate — what a prepared graph's tap
    /// format must still match before it is started.
    static func nominalSampleRate(of device: AudioDeviceID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr, rate > 0 else {
            return nil
        }
        return rate
    }

    // NOTE: device *pinning* (kAudioOutputUnitProperty_CurrentDevice or
    // AUAudioUnit.setDeviceID on the input node) was probed on macOS 26 and leaves
    // the engine running with a silent tap — do not reintroduce it on AVAudioEngine.
}
