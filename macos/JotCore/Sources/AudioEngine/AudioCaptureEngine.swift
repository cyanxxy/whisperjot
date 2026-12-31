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

    /// Each tap captures its own converter. On the write queue remember
    /// the last one fed so its buffered samples reach the file and live sink
    /// before a format change or stop.
    private var pendingConverter: AVAudioConverter?
    private var lostOpeningAudio = false
    private var restartedBeforeAudio = false
    private var engine: (any CaptureGraph)?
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
    private var outputFile: AVAudioFile?
    /// The default input at session start — used to DETECT changes, never to pin.
    private var sessionDevice: AudioDeviceID?
    private var configObserver: NSObjectProtocol?

    private let queue = DispatchQueue(label: "com.ammaar.jot.audio.write", qos: .userInitiated)
    private let stateLock = NSLock()
    private var framesWritten: Int64 = 0
    /// Coalesces concurrent `stop()` calls so every caller awaits the same
    /// finished teardown and receives the complete `AudioCaptureResult`.
    private var stopTask: Task<AudioCaptureResult, Never>?
    /// Raised by stop() before it awaits anything; a rebuild that sees it stands
    /// down. Distinct from `stopped`, which must stay false until every queued
    /// buffer has been written — that is what the tail drain is for.
    private var stopping = false
    private var stopped = false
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

    // Level metering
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
    /// Under stateLock: buffers delivered since the session began, and how often
    /// a graph that stopped delivering was rebuilt (`watchForStall`).
    private var buffersDelivered: UInt64 = 0
    private var stallRestarts = 0
    /// Write queue only: the hardware rate the current graph's tap was installed
    /// at — what a warm start must still match (`WarmGraphCheck`).
    private var builtSampleRate: Double?
    /// Write queue only: spots a route replaying one buffer (`StuckInputDetector`).
    private var stuckInput = StuckInputDetector()

    private let convert: @Sendable (AVAudioConverter, AVAudioPCMBuffer, AVAudioPCMBuffer) throws -> Void
    private let makeGraph: @Sendable () -> any CaptureGraph
    /// How long a running microphone may deliver nothing before it is rebuilt.
    private let stallAfter: TimeInterval
    /// How long a started microphone may take to deliver its first buffer.
    /// nil asks `FirstBufferWatchdog` for the current transport's allowance.
    private let firstBufferDeadline: TimeInterval?

    public convenience init() {
        self.init(makeGraph: { MicrophoneGraph() })
    }

    /// Test seam: the end-to-end tests script the microphone and run everything
    /// above it for real.
    init(
        makeGraph: @escaping @Sendable () -> any CaptureGraph, stallAfter: TimeInterval = 2,
        firstBufferDeadline: TimeInterval? = nil,
        convert: @escaping @Sendable (AVAudioConverter, AVAudioPCMBuffer, AVAudioPCMBuffer) throws -> Void = AudioCaptureEngine.convertBuffer
    ) {
        self.convert = convert
        self.makeGraph = makeGraph
        self.stallAfter = stallAfter
        self.firstBufferDeadline = firstBufferDeadline
    }

    deinit {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
        }
        engine?.stop()
    }

    // MARK: - Lifecycle

    /// Build + prepare the capture graph during idle so the key press only pays
    /// engine.start(). Returns true when the graph is warm and ready to reuse.
    @discardableResult
    public func prewarm() -> Bool {
        // Called off-main (WarmEnginePool's utility task), so waiting on the
        // queue here costs nothing anyone can see.
        queue.sync {
            if isPrewarmed { return true }
            // Read BEFORE building. The graph binds to whatever was default when
            // inputNode was touched; reading afterwards could stamp an old-route
            // graph with the new route's id, pass start()'s match check, and
            // record the first dictation on new AirPods from the wrong mic.
            let device = AudioInputDevices.currentDefaultID()
            do {
                try buildEngine(reason: "prewarm", start: false)
                // The route moved mid-build (75–135ms on Bluetooth): which device
                // the graph caught is unknowable, so it is worth nothing.
                guard AudioInputDevices.currentDefaultID() == device else {
                    Log.audio.info("prewarm discarded: the default input changed while the graph was being built")
                    tearDownEngine()
                    return false
                }
                isPrewarmed = true
                prewarmedDevice = device
                return true
            } catch {
                // Prewarm is an optimization, never a failure mode — the session's
                // own start() will build fresh and report any real problem.
                Log.audio.info("prewarm skipped: \(String(describing: error), privacy: .public)")
                tearDownEngine()
                return false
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
        withStateLock {
            pcmSink = pcmSink0
            framesWritten = 0
            stopTask = nil
            stopping = false
            stopped = false
            tail = TailDrainTracker()
            gapMarkers = []
            lostOpeningAudio = false
            restartedBeforeAudio = false
            consecutiveWriteFailures = 0
            writeFailureReported = false
            peakLevel = 0
            writtenPeakLevel = 0
            meteringDidRun = false
            meteringBlindReported = false
            writtenPeakDidRun = false
            firstBufferLogged = false
            startedClock = startClock
            watchdogRestarts = 0
            stallRestarts = 0
        }

        // The queue is idle at key-down (no observer exists yet, so no rebuild
        // can be pending): this is a hop, not a wait, and the warm path still
        // pays only engine.start().
        try queue.sync {
            try? FileManager.default.removeItem(at: url)
            outputFile = try AVAudioFile(
                forWriting: url,
                settings: targetFormat.settings,
                commonFormat: .pcmFormatInt16,
                interleaved: true
            )
            sessionDevice = AudioInputDevices.currentDefaultID()
            rebuildCount = 0
            stuckInput = StuckInputDetector()
            // Reuse the prepared graph unless the input device — or its format —
            // moved under us while it sat idle.
            if isPrewarmed, let engine {
                let currentRate = sessionDevice.flatMap(AudioInputDevices.nominalSampleRate(of:))
                if WarmGraphCheck.isReusable(
                    prewarmedDevice: prewarmedDevice,
                    sessionDevice: sessionDevice,
                    builtSampleRate: builtSampleRate,
                    currentSampleRate: currentRate
                ) {
                    isPrewarmed = false
                    do {
                        try startGraph(engine)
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
            do {
                try buildEngine(reason: "start", start: true)
            } catch {
                outputFile = nil
                throw error
            }
        }
    }

    public func stop() async -> AudioCaptureResult {
        // Raised before the first await: from here on, a config-change rebuild
        // that reaches the write queue stands down instead of opening an engine
        // nobody will ever stop. Concurrent callers coalesce onto the same task.
        let task = withStateLock { () -> Task<AudioCaptureResult, Never> in
            if let existing = stopTask { return existing }
            stopping = true
            let tailMark = tail.mark
            let created = Task { [self] in
                await self.performStop(tailMark: tailMark)
            }
            stopTask = created
            return created
        }
        return await task.value
    }

    private func performStop(tailMark: UInt64) async -> AudioCaptureResult {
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
            if let file = self.outputFile { self.finishConversion(into: file) }
            self.withStateLock { self.stopped = true; self.pcmSink = nil }
            self.releaseEngine()
            self.outputFile = nil
        }

        let (frames, gaps, peak, writtenPeak, metered, written) = withStateLock {
            (framesWritten, gapMarkers, peakLevel, writtenPeakLevel, meteringDidRun, writtenPeakDidRun)
        }
        if metered, written {
            Log.audio.info("peak tap=\(peak, format: .fixed(precision: 3)) written=\(writtenPeak, format: .fixed(precision: 3)) delta=\(writtenPeak - peak, format: .fixed(precision: 3))")
        }
        // Take the louder of tap peak (now all-channel) and the converted mono
        // CAF peak so a quiet channel or format quirk can never discard real
        // recorded speech as silence.
        let effectivePeak: Float
        if metered, written {
            effectivePeak = max(peak, writtenPeak)
        } else if written {
            effectivePeak = writtenPeak
        } else {
            effectivePeak = peak
        }
        var result = AudioCaptureResult(
            framesWritten: frames,
            durationSeconds: Double(frames) / targetFormat.sampleRate,
            gapMarkers: gaps,
            peakLevel: effectivePeak,
            peakIsTrustworthy: metered || written
        )
        (result.lostOpeningAudio, result.restartedBeforeAudio) = withStateLock { (lostOpeningAudio, restartedBeforeAudio) }
        return result
    }

    /// Resolves when a buffer stamped after `mark` lands, or when the cap expires
    /// — whichever comes first. Buffers that were merely queued at key-up do not
    /// count (`TailDrainTracker`). Never resumes twice: the continuation is
    /// cleared under the lock before it is resumed.
    private func awaitTailBuffer(after mark: UInt64, timeoutSeconds: Double) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let parked = withStateLock { () -> Bool in
                guard !stopped, tailWaiter == nil, tail.park(after: mark) else { return false }
                tailWaiter = continuation
                return true
            }
            guard parked else {
                continuation.resume()
                return
            }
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
        let waiter = withStateLock { () -> CheckedContinuation<Void, Never>? in
            let waiter = tailWaiter
            tailWaiter = nil
            tail.unpark()
            return waiter
        }
        waiter?.resume()
    }

    /// Write queue: buffer `stamp` is done, written or not. Wakes stop() only if
    /// this is the buffer it is waiting for.
    private func landTailBuffer(_ stamp: UInt64) {
        let waiter = withStateLock { () -> CheckedContinuation<Void, Never>? in
            guard tail.land(stamp) else { return nil }
            let waiter = tailWaiter
            tailWaiter = nil
            return waiter
        }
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

        let engine = makeGraph()

        // Tap at the hardware format; conversion to 16k mono happens on our queue.
        let hwFormat = engine.hardwareFormat
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw CaptureError.noInputDevice
        }
        let mixFormat = ChannelMixer.monoFormat(for: hwFormat)
        let converter = AVAudioConverter(from: mixFormat ?? hwFormat, to: targetFormat)
        guard let converter else { throw CaptureError.converterUnavailable }
        builtSampleRate = hwFormat.sampleRate

        let hwRate = hwFormat.sampleRate
        do {
            try engine.installTap(format: hwFormat) { [weak self] buffer in
                self?.ingest(buffer, mixFormat: mixFormat, converter: converter, hwRate: hwRate)
            }
        } catch {
            throw CaptureError.engineStart(String(describing: error))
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
            try startGraph(engine)
        } catch {
            tearDownEngine()
            throw CaptureError.engineStart(String(describing: error))
        }

        Log.audio.info("AudioCaptureEngine: engine running (\(reason, privacy: .public); hw=\(Int(hwFormat.sampleRate))Hz/\(hwFormat.channelCount)ch, device=\(self.sessionDevice.map(String.init) ?? "default", privacy: .public))")
    }

    /// Observe THIS engine only. Rebuilding creates a new engine which posts its
    /// own configuration-change on start — observing all engines (object: nil)
    /// created an infinite rebuild loop that captured zero frames.
    private func observeConfigurationChanges(of engine: any CaptureGraph) {
        dispatchPrecondition(condition: .onQueue(queue))
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
        }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine.notificationSource, queue: nil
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
        engine?.stop()
    }

    private func releaseEngine() {
        dispatchPrecondition(condition: .onQueue(queue))
        engine = nil
        isPrewarmed = false
        prewarmedDevice = nil
        builtSampleRate = nil
    }

    /// Apple AVAudioEngine.start and AVAudioNode tap docs (2026-12-30)
    /// give no guarantee that start returns before the first callback.
    private func startGraph(_ engine: any CaptureGraph) throws {
        dispatchPrecondition(condition: .onQueue(queue))
        // Starting can itself change the route or deliver the first buffer.
        observeConfigurationChanges(of: engine)
        let armed = withStateLock { () -> UInt64 in
            startGeneration += 1
            return startGeneration
        }
        try engine.start()

        // Only a successful start gets a timer and the full transport allowance.
        let transport = AudioInputDevices.transportDescription()
        let deadline = firstBufferDeadline ?? FirstBufferWatchdog.deadline(forTransport: transport)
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
            if decision == .restart {
                watchdogRestarts += 1
                if framesWritten == 0 { restartedBeforeAudio = true }
            }
            return (decision, framesWritten)
        }
        switch decision {
        case .fine:
            watchForStall(armed: armed)
        case .restart:
            // Nothing reached the tap: the engine is "running" on a dead route.
            // Rebuild in place; any audio already on disk stays, and the seam is
            // marked so the meta shows the hole. With none on disk there is no
            // marker: zero already means a harmless route change, and
            // `restartedBeforeAudio` carries the fact instead.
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

    /// The first buffer proves the mic started, not that it keeps going: a
    /// route can die mid-sentence with the engine still "running" and nothing
    /// posted. Buffers come every 100–400 ms, so `stallAfter` without one is
    /// a dead mic.
    private func watchForStall(armed: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        let seen = withStateLock { buffersDelivered }
        queue.asyncAfter(deadline: .now() + stallAfter) { [weak self] in
            self?.checkForStall(armed: armed, seen: seen)
        }
    }

    private func checkForStall(armed: UInt64, seen: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        let (watching, stalled, restarts, seam) = withStateLock { () -> (Bool, Bool, Int, Double) in
            let watching = !stopping && armed == startGeneration
            let stalled = watching && buffersDelivered == seen
            let seam = Double(framesWritten) / targetFormat.sampleRate
            if stalled {
                stallRestarts += 1
                if gapMarkers.last != seam { gapMarkers.append(seam) }
            }
            return (watching, stalled, stallRestarts, seam)
        }
        guard watching else { return }
        guard stalled else { return watchForStall(armed: armed) }
        guard restarts <= FirstBufferWatchdog.maxRestarts else {
            Log.audio.error("the mic keeps going silent — giving up")
            onEngineDied?("Mic stopped sending sound")
            return
        }
        Log.audio.warning("no audio for \(self.stallAfter, format: .fixed(precision: 1))s at \(seam, format: .fixed(precision: 2))s on \(AudioInputDevices.transportDescription(), privacy: .public) — restarting the mic")
        do {
            try buildEngine(reason: "stall watchdog", start: true, standDownIfStopping: true)
        } catch {
            Log.audio.error("AudioCaptureEngine: stall restart failed: \(error)")
            onEngineDied?("Mic stopped working")
        }
    }

    private func tearDownEngine() {
        stopEngine()
        releaseEngine()
    }

    /// Arrives on whatever thread AVFoundation posts from, so it reads nothing:
    /// the engine is only ever looked at on the write queue.
    private func handleConfigurationChange(from source: (any CaptureGraph)?) {
        queue.async { [weak self] in
            self?.respondToConfigurationChange(from: source)
        }
    }

    private func respondToConfigurationChange(from source: (any CaptureGraph)?) {
        dispatchPrecondition(condition: .onQueue(queue))
        let (isStopping, frames) = withStateLock { (stopping, framesWritten) }
        let newDefault = AudioInputDevices.currentDefaultID()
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

    // AVAudioConverterOutputStatus (Apple, 2026-12-25). An empty output
    // while priming is normal. Only an actual conversion error loses input.
    static func convertBuffer(_ converter: AVAudioConverter, _ input: AVAudioPCMBuffer, _ out: AVAudioPCMBuffer) throws {
        var fed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return input
        }
        if let error { throw error }
        if status == .error { throw CaptureError.converterUnavailable }
    }

    private func markGapAndLand(_ stamp: UInt64?) {
        withStateLock {
            if framesWritten == 0 { lostOpeningAudio = true }
            let seam = Double(framesWritten) / targetFormat.sampleRate
            if gapMarkers.last != seam { gapMarkers.append(seam) }
        }
        if let stamp { landTailBuffer(stamp) }
    }

    // Apple AVAudioConverter.convert and AVAudioConverterInputStatus,
    // reviewed 2026-12-26. noDataNow leaves delayed samples in the converter.
    static func drain(_ converter: AVAudioConverter, emit: (AVAudioPCMBuffer) -> Void) throws {
        guard let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: 4096) else {
            throw CaptureError.converterUnavailable
        }
        while true {
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, flag in
                flag.pointee = .endOfStream
                return nil
            }
            if let error { throw error }
            guard status != .error else { throw CaptureError.converterUnavailable }
            if out.frameLength > 0 { emit(out) }
            if status == .endOfStream { return }
            guard out.frameLength > 0 else { throw CaptureError.converterUnavailable }
        }
    }

    private func finishConversion(into file: AVAudioFile) {
        guard let converter = pendingConverter else { return }
        pendingConverter = nil
        do {
            try Self.drain(converter) { write($0, into: file, stamp: nil) }
        } catch {
            Log.audio.error("AudioCaptureEngine: converter drain failed: \(error)")
            markGapAndLand(nil)
        }
    }

    private func ingest(_ buffer: AVAudioPCMBuffer, mixFormat: AVAudioFormat?, converter: AVAudioConverter, hwRate: Double) {
        logFirstBufferIfNeeded(buffer)
        meterLevel(of: buffer)
        let stamp = withStateLock { () -> UInt64 in
            if deliveredGeneration != startGeneration {
                deliveredGeneration = startGeneration
                watchdogRestarts = 0
            }
            buffersDelivered += 1
            return tail.deliver()
        }
        queue.async { [weak self] in
            guard let self, let outputFile = self.outputFile, !self.withStateLock({ self.stopped }) else { return }
            let verdict = self.stuckInput.observe(buffer)
            guard verdict == .fresh else {
                self.landTailBuffer(stamp)
                self.handleStuckInput(verdict)
                return
            }

            let ratio = self.targetFormat.sampleRate / hwRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: self.targetFormat, frameCapacity: capacity) else {
                self.markGapAndLand(stamp)
                return
            }

            let input: AVAudioPCMBuffer
            if let mixFormat {
                guard let mixed = ChannelMixer.mix(buffer, to: mixFormat) else {
                    Log.audio.error("AudioCaptureEngine: could not mix \(buffer.format.channelCount) channels")
                    self.markGapAndLand(stamp)
                    return
                }
                input = mixed
            } else {
                input = buffer
            }

            if self.pendingConverter !== converter {
                self.finishConversion(into: outputFile)
                self.pendingConverter = converter
            }
            do {
                try self.convert(converter, input, out)
            } catch {
                Log.audio.error("AudioCaptureEngine: convert failed: \(error)")
                self.markGapAndLand(stamp)
                return
            }
            self.write(out, into: outputFile, stamp: stamp)
        }
    }

    private func write(_ out: AVAudioPCMBuffer, into outputFile: AVAudioFile, stamp: UInt64?) {
        guard out.frameLength > 0 else {
            if let stamp { landTailBuffer(stamp) }
            return
        }
        self.recordWrittenPeak(out)
        do {
            try outputFile.write(from: out)
            let sink = self.withStateLock { () -> (@Sendable (Data) -> Void)? in
                self.framesWritten += Int64(out.frameLength)
                self.consecutiveWriteFailures = 0
                return self.pcmSink
            }
            // A stop() waiting on the tail can finish now — if this is the
            // buffer the HAL was filling at key-up, it is the audio that used
            // to be thrown away.
            if let stamp { landTailBuffer(stamp) }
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
            markGapAndLand(stamp)
            let (failing, shouldReport) = self.withStateLock { () -> (Int, Bool) in
                self.consecutiveWriteFailures += 1
                let failing = self.consecutiveWriteFailures
                let shouldReport = failing >= Self.writeFailureBufferThreshold && !self.writeFailureReported
                if shouldReport { self.writeFailureReported = true }
                return (failing, shouldReport)
            }
            if shouldReport {
                Log.audio.error("AudioCaptureEngine: \(failing) consecutive write failures — ending the session (F22)")
                self.onWriteFailure?()
            }
        }
    }

    /// Write queue. A replayed buffer holds nothing the user said, so it is never
    /// written: the recording keeps a gap marker where the speech should be, and
    /// the mic is restarted while the user is still talking.
    private func handleStuckInput(_ verdict: StuckInputDetector.Verdict) {
        dispatchPrecondition(condition: .onQueue(queue))
        let (isStopping, seam) = withStateLock { () -> (Bool, Double) in
            let seam = Double(framesWritten) / targetFormat.sampleRate
            if gapMarkers.last != seam { gapMarkers.append(seam) }
            return (stopping, seam)
        }
        guard !isStopping else { return }
        switch verdict {
        case .fresh, .repeated:
            return
        case .restart:
            Log.audio.warning("the mic is replaying one buffer at \(seam, format: .fixed(precision: 2))s on \(AudioInputDevices.transportDescription(), privacy: .public) — restarting it")
            do {
                try buildEngine(reason: "stuck input", start: true, standDownIfStopping: true)
            } catch {
                Log.audio.error("AudioCaptureEngine: stuck-input restart failed: \(error)")
                onEngineDied?("Mic stopped working")
            }
        case .giveUp:
            Log.audio.error("the mic still replays one buffer after \(StuckInputDetector.maxRestarts) restarts — giving up")
            onEngineDied?("Mic stopped sending sound")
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
        guard buffer.frameLength > 0 else { return }
        guard let rms = Self.meanSquareRoot(of: buffer) else {
            reportMeteringBlind(buffer)
            return
        }
        // Compressive curve: quiet speech lands mid-range instead of hugging the
        // floor, loud speech saturates gracefully — the bars feel ALIVE.
        let level = AudioLevelCurve.level(fromRMS: rms)
        let callback = withStateLock { () -> (@Sendable (Float) -> Void)? in
            peakLevel = max(peakLevel, level)
            meteringDidRun = true
            return levelCallback
        }
        callback?(level)
    }

    /// Max RMS across all input channels (Float32, Int16, or Int32; interleaved
    /// or non-interleaved), with zero heap allocations on the audio thread.
    /// Checking every channel ensures a mic plugged into Input 2+ of a
    /// multi-channel USB interface is never misread as silence.
    static func meanSquareRoot(of buffer: AVAudioPCMBuffer) -> Float? {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return nil }
        let channels = max(1, Int(buffer.format.channelCount))
        let isInterleaved = buffer.format.isInterleaved
        let stride = isInterleaved ? channels : 1
        let count = vDSP_Length(frameCount)

        if let floatData = buffer.floatChannelData {
            var maxRMS: Float = 0
            for ch in 0..<channels {
                var rms: Float = 0
                let ptr = isInterleaved ? floatData[0].advanced(by: ch) : floatData[ch]
                vDSP_rmsqv(ptr, vDSP_Stride(stride), &rms, count)
                if rms > maxRMS { maxRMS = rms }
            }
            return maxRMS
        }
        if let int16Data = buffer.int16ChannelData {
            let scale = 1.0 / 32_768.0
            var maxRMS: Float = 0
            for ch in 0..<channels {
                let ptr = isInterleaved ? int16Data[0].advanced(by: ch) : int16Data[ch]
                var sumSq = 0.0
                var idx = 0
                for _ in 0..<frameCount {
                    let v = Double(ptr[idx]) * scale
                    sumSq += v * v
                    idx += stride
                }
                let rms = Float((sumSq / Double(frameCount)).squareRoot())
                if rms > maxRMS { maxRMS = rms }
            }
            return maxRMS
        }
        if let int32Data = buffer.int32ChannelData {
            let scale = 1.0 / 2_147_483_648.0
            var maxRMS: Float = 0
            for ch in 0..<channels {
                let ptr = isInterleaved ? int32Data[0].advanced(by: ch) : int32Data[ch]
                var sumSq = 0.0
                var idx = 0
                for _ in 0..<frameCount {
                    let v = Double(ptr[idx]) * scale
                    sumSq += v * v
                    idx += stride
                }
                let rms = Float((sumSq / Double(frameCount)).squareRoot())
                if rms > maxRMS { maxRMS = rms }
            }
            return maxRMS
        }
        return nil
    }

    private func reportMeteringBlind(_ buffer: AVAudioPCMBuffer) {
        let shouldLog = withStateLock { () -> Bool in
            let first = !meteringBlindReported
            meteringBlindReported = true
            return first
        }
        guard shouldLog else { return }
        Log.audio.error("level metering blind: unreadable buffer format \(buffer.format, privacy: .public) — falling back to the written-peak measurement")
    }

    /// The peak that cannot be blinded: `out` is always `targetFormat`.
    private func recordWrittenPeak(_ out: AVAudioPCMBuffer) {
        guard out.frameLength > 0, let rms = Self.meanSquareRoot(of: out) else { return }
        let level = AudioLevelCurve.level(fromRMS: rms)
        withStateLock {
            writtenPeakLevel = max(writtenPeakLevel, level)
            writtenPeakDidRun = true
        }
    }

    /// Phase 0: the number that actually matters for capture latency, and the one
    /// any voice-processing watchdog must be calibrated against.
    private func logFirstBufferIfNeeded(_ buffer: AVAudioPCMBuffer) {
        let startedClock = withStateLock { () -> DispatchTime? in
            guard !firstBufferLogged else { return nil }
            firstBufferLogged = true
            return self.startedClock
        }
        guard let startedClock else { return }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - startedClock.uptimeNanoseconds) / 1_000_000
        let sampleRate = Int(buffer.format.sampleRate)
        let channelCount = buffer.format.channelCount
        let commonFormatRaw = buffer.format.commonFormat.rawValue
        let isInterleaved = buffer.format.isInterleaved
        let frameLength = buffer.frameLength
        // Keep CoreAudio HAL IPC off the realtime audio tap thread.
        queue.async {
            Log.audio.info("first buffer: \(ms, format: .fixed(precision: 1))ms after start on \(AudioInputDevices.currentDefaultName() ?? "unknown", privacy: .public) [\(AudioInputDevices.transportDescription(), privacy: .public)] — tap \(sampleRate)Hz/\(channelCount)ch/\(commonFormatRaw)\(isInterleaved ? "/interleaved" : ""), \(frameLength) frames")
        }
    }

    public enum CaptureError: Error, Equatable {
        case noInputDevice
        case converterUnavailable
        case engineStart(String)
    }
}
