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

/// The brain: translates hotkey intents into session lifecycle via the pure
/// DictationStateMachine, drives audio → transcription → insertion, and owns the
/// per-session folder + meta.json writes.
///
/// M2 scope: one session at a time (overlapping in-flight sessions arrive with M3's
/// async transcription). All state hops through the main actor.
@MainActor
public final class DictationCoordinator: ObservableObject {
    // Observable surface for the HUD / status item.
    @Published public private(set) var state: DictationState = .idle
    @Published public private(set) var micLevel: Float = 0
    @Published public private(set) var coachingHint: String?

    // Keep a reference to this run's last delivery. An edit or Retry can
    // replace its text after insertion. Deletion must never select an older row.
    private var lastDelivery: (id: UUID, folder: URL, unsavedText: String?)?
    // The receipt describes what landed, even when Paste Last still
    // refers to a previous session, or History has already been edited.
    public private(set) var insertedWordCount: Int?

    public var lastResult: String? {
        guard let lastDelivery else { return nil }
        if let saved = SessionMeta.read(from: lastDelivery.folder) {
            guard saved.id == lastDelivery.id else { return nil }
            return saved.cleanedTranscript ?? lastDelivery.unsavedText
        }
        guard FileManager.default.fileExists(atPath: lastDelivery.folder.path) else { return nil }
        return lastDelivery.unsavedText
    }

    public func clearLastResult() {
        lastDelivery = nil
    }

    public enum ManualPaste: Sendable {
        case busy, unavailable
        case delivered(InsertionOutcome)
    }

    private var manualPaste: Task<InsertionOutcome, Never>?

    public func pasteLast(in context: DictationContext) async -> ManualPaste {
        guard canStartWork, state.isAtRest, manualPaste == nil else { return .busy }
        guard let text = lastResult, !text.isEmpty else { return .unavailable }
        let task = Task { @MainActor [insertion] in
            guard !Task.isCancelled else { return InsertionOutcome.frontmostChanged }
            return await insertion.insert(text, context: context, allowSubmit: false)
        }
        manualPaste = task
        defer { manualPaste = nil }
        return await withTaskCancellationHandler {
            .delivered(await task.value)
        } onCancel: { task.cancel() }
    }

    private struct Session {
        let id: UUID
        let folder: URL
        let startedAt: Date
        var context: DictationContext
        var meta: SessionMeta
        var transcriptSaved = false
        /// Peak mic level from capture — silence vs dropped-transcript evidence.
        var peakLevel: Float = 1.0
        /// False when nothing measured the loudness — `peakLevel` is then a
        /// placeholder, not evidence of silence.
        var peakIsTrustworthy = true
        /// The clip MEASURABLY rose above the room (false when the room was
        /// never measured). Recorded at finalize so the empty-transcript call
        /// judges the clip on the same evidence that let it upload.
        var roseAboveRoom = false
        var lostOpeningAudio = false
        var saveForWake = false
    }

    /// Below this metered peak the user simply didn't speak (F9b). Scale matches
    /// AudioCaptureEngine's onLevel; whisper-quiet speech peaks well above it.
    ///
    /// `nonisolated`: an immutable `Float` has no reason to be main-actor bound,
    /// and the metering tests compare against it from outside the actor.
    nonisolated static let silencePeakThreshold: Float = 0.06
    /// Clips shorter than this can't contain a word — never sent to the API
    /// (dogfood: a 0.19s blip got uploaded, errored, and showed as Failed).
    static let minimumSendableDuration: Double = 0.4
    /// Zero frames on a hold shorter than this is an accidental blip, not an
    /// engine failure — the first buffer simply hadn't arrived yet.
    static let blipHoldThreshold: TimeInterval = 0.8
    /// Releasing the key a beat before the last word is finished is a NORMAL
    /// human gesture — the hand anticipates the mouth. When the user is still
    /// speaking at key-up, keep capturing until they actually stop.
    /// Costs nothing in the common case: already-quiet releases stop instantly.
    static let trailingSpeechThreshold: Float = 0.08
    /// Quiet this long ⇒ they finished the word.
    static let trailingQuietToStop: TimeInterval = 0.25
    /// Hard cap so a noisy room can never hold a session open.
    static let trailingCaptureCap: TimeInterval = 1.5
    /// A level older than this says nothing about now: the microphone went
    /// quiet on us. Buffers run 100–400 ms, so a live one is always newer.
    static let levelGoesStaleAfter: TimeInterval = 0.5
    /// How far above the measured room a level must sit to still read as speech.
    /// Only ever raises the bar from `trailingSpeechThreshold`, never lowers it.
    /// A room wanders a few dB either side of its floor; speech in the 11 real
    /// dictations of 2026-12-25 sat 15 dB and more above it.
    static let trailingFloorMarginDB: Double = 6
    /// The session must have shown at least this much separation between speech
    /// and room before we trust its energy readings enough to stop early. Below
    /// it we keep today's behaviour: run to the cap and never clip a word.
    static let trailingTrustSNR: Double = 12
    /// A mis-estimated floor must never make ordinary speech read as quiet.
    static let trailingRelativeCap: Float = 0.30
    /// Nothing rose this far above the room ⇒ nobody spoke, whatever the
    /// absolute peak says. Used to classify an empty transcript honestly.
    static let emptyTranscriptSNRThreshold: Double = 8
    /// A discard needs BOTH a quiet absolute peak and no separation from the
    /// room. This clause can only ever prevent a discard, never cause one.
    static let discardSNRThreshold: Double = 6
    /// Sound this quiet that never varies by this much is a room, or a mic
    /// sending its own hiss, over the absolute peak gate or not: speech moves
    /// by tens of dB. Loud steady sound is still sent, in case we are wrong.
    static let flatSeparationDB: Double = 3
    static let flatPeakDBFS: Double = -40

    /// What to tell someone who pressed the key while the previous dictation
    /// was still finishing. Named by what the app is doing, because "busy" on
    /// its own reads as a bug.
    static func busyHint(for state: DictationState) -> String {
        switch state {
        case .transcribing: return "Still transcribing the last one — one moment"
        case .inserting: return "Still placing the last one — one moment"
        case .finalizing: return "Still finishing the last one — one moment"
        default: return "One moment — the last dictation hasn't finished"
        }
    }

    /// F20: soft warning at 9:00, hard stop + transcribe at 10:00.
    static let recordingWarnSeconds: TimeInterval = 540
    static let recordingCapSeconds: TimeInterval = 600

    private var capWarnTask: Task<Void, Never>?
    private var capStopTask: Task<Void, Never>?
    /// The in-flight transcription task — cancelled when the user cancels the
    /// session (audit L8: Esc previously left the network work running).
    private var inFlightTask: Task<Void, Never>?
    /// The engine stop a finalize kicked off, still draining. An Esc that lands
    /// in that window takes the REAL result from here — without it, the cancel
    /// saw no capture and no persisted duration, read 0s, and deleted a
    /// recording of any length.
    private var pendingStop: (sessionID: UUID, task: Task<AudioCaptureResult, Never>)?
    /// Finalize/cancel continuations still running after the state already moved
    /// on. Tracked so quitting can wait for the CAF to close and meta to land.
    private var pendingTeardowns: [UUID: Task<Void, Never>] = [:]
    /// Set once the app has asked to quit. A finalize then stops at "recorded
    /// on disk" — no trailing capture, no upload, nothing typed at the cursor.
    private var isTerminating = false

    /// Folder of the live session, if any — Delete All must not sweep it (audit L7).
    public var activeSessionFolder: URL? { session?.folder }

    /// `didSet` rather than a teardown call at each exit, because there are a
    /// dozen places that clear this — four early returns in `completeFinalize`
    /// alone (blip, zero frames, sub-0.4s, digital silence), plus cancel, error
    /// and warming paths. Every one of them must close the socket, and patching
    /// them individually is how one gets missed: the miss leaves an orphaned
    /// socket with an unclosed activity, still billing and still holding the
    /// actor, whose only remaining terminator is a timeout. A double-tap of the
    /// hotkey would leave two.
    private var session: Session? {
        didSet {
            guard oldValue?.id != session?.id else { return }
            partialPump?.cancel()
            partialPump = nil
            partialTranscript = ""
            liveCorrection = nil
            lastInterim = ""
            guard let live = liveSession else { return }
            liveSession = nil
            Task { await live.abort() }
        }
    }
    /// The socket for the CURRENT session, if live mode is on and it opened.
    /// Never outlives `session` — see the `didSet` above.
    private var liveSession: LiveTranscribing?
    /// Latched at key-down, not read per-use: the user toggling the setting
    /// mid-dictation must not make one recording half-live.
    private var liveActiveForSession = false
    /// The words the model currently thinks it heard. Display only — never
    /// inserted, never stored. Cleared whenever a session ends so a fast second
    /// dictation cannot show the previous one's tail.
    @Published public private(set) var partialTranscript: String = ""
    private var partialPump: Task<Void, Never>?
    /// Combine Published and receive(on:options:), checked 2026-12-30.
    /// Subscribers must receive the text and edit together across a queue hop.
    @Published public private(set) var liveCorrection: TranscriptDiff.Correction?
    /// The last interim hypothesis — close to literally what was said, and the
    /// left-hand side of the diff.
    private var lastInterim: String = ""
    private var capture: AudioCapturing?
    /// Most recent metered level — decides whether the user was mid-word when
    /// they released the key.
    private var latestLevel: Float = 0
    private var latestLevelAt = DispatchTime.now()
    /// How loud the room is. Always measured, never in charge: what it feeds is
    /// gated on `noiseHandlingActive`, what it records is not.
    private var noiseFloor = NoiseFloorEstimator()
    /// Why the last session ended with no speech — the pill copy differs, nothing
    /// else does, so this rides alongside the outcome instead of widening the
    /// state machine for a string.
    public private(set) var lastSilenceReason: SilenceReason = .noSpeech
    /// The experiment's state, read ONCE at key-down. A toggle flipped while the
    /// pill is up must not change the rules the live recording is judged by.
    private var noiseHandlingActive = false
    /// Space-lock (or UI hands-free) that arrived while the engine was still
    /// coming up — applied on engineStarted, cleared when the session ends.
    private var pendingLockIn = false

    /// A hands-free session (UI-started, or Space-locked during warming) whose
    /// engine is not up yet — hands-free in every way but the state name. The
    /// app needs it to treat a dictation-key press then as the stop it is.
    public var isHandsFreePending: Bool { state == .warming && pendingLockIn }

    /// Shares the path observation with the queue that takes over offline recordings.
    public weak var retryQueue: RetryQueue?

    /// Synchronous with the accepted transition, before the screen
    /// observes the result or another press replaces this session.
    public var onServiceReply: ((ServiceRequest, ServiceReply) -> Void)?
    public var activeProvider: SettingsStore.TranscriptionProvider? { session?.context.provider }

    /// Allows setup to follow an accepted start without scanning History by date.
    public var onSessionBegan: ((_ id: UUID, _ target: String?) -> Void)?
    /// Fired after every meta.json write — the app mirrors sessions into HistoryStore.
    public var onSessionUpdate: ((SessionMeta, URL) -> Void)?
    /// Begin observing edits only for an uninterrupted foreground delivery.
    public var onInserted: ((String) -> Void)?
    /// Why delivered text may be missing words, which the text cannot show.
    public enum MissingWords: Sendable {
        /// The model stopped before the end of the audio. A Retry may hear it.
        case modelStoppedEarly
        /// The recording itself has a hole, or ended before the user did.
        case microphoneDroppedOut
    }
    /// Fired once such a dictation's text is delivered.
    public var onWordsMissing: ((MissingWords) -> Void)?
    /// The microphone delivered its first sound of this dictation. `.recording`
    /// only means the engine was started: a Bluetooth headset took another
    /// 0.7 s after that (2026-12-25), and words spoken meanwhile are lost.
    public var onFirstAudio: (() -> Void)?
    /// The session `onFirstAudio` has fired for.
    private var hearing: UUID?
    /// Fired when a session's artifacts were discarded entirely (blips, no-speech,
    /// short cancels) — the app removes its History row. Disk mirrors the UI:
    /// what History doesn't show, we don't store.
    public var onSessionDiscard: ((UUID) -> Void)?

    /// Cancelled recordings at least this long stay recoverable in History —
    /// an accidental Esc after minutes of dictation must not destroy the words.
    static let cancelKeepThreshold: Double = 10

    private let audioFactory: @MainActor () -> AudioCapturing
    private let transcription: TranscriptionServicing
    private let insertion: TextInserting
    private let contextProvider: @MainActor () -> DictationContext
    /// Injectable clock so hold-duration classification is testable.
    private let now: () -> Date
    /// Injectable so the noise behaviours can be exercised both ways headlessly,
    /// without a UserDefaults round-trip in the test.
    private let noiseHandlingEnabled: @MainActor () -> Bool
    private let currentProvider: @MainActor () -> SettingsStore.TranscriptionProvider?
    /// Whether a live transcript could be what the user said; the batch path
    /// asks for itself.
    private let couldHaveBeenSaid: @MainActor (String) -> Bool
    /// Injectable because the real check reads SYSTEM-WIDE state. Left un-injected,
    /// every begin-a-session test fails on any machine that happens to have secure
    /// input held — a stuck loginwindow after a lock screen, or Terminal's Secure
    /// Keyboard Entry — which is a coin flip for a contributor, not a bug in
    /// their change.
    private let secureInputActive: @MainActor () -> Bool
    private let shouldCueWaitForAudio: @MainActor () -> Bool
    /// Whether this dictation's "listening" cue waits for the first sound.
    /// Decided once, before `.warming` is published: the default input can
    /// change afterwards, and what the user was told cannot.
    public private(set) var cueWaitsForAudio = false
    /// Returns a live session, or nil when live mode is off or unavailable.
    /// Receives an async getter for the current session's screen vocabulary
    /// hints (bounded so a slow AX read never stalls a live handshake).
    private let makeLiveSession: @MainActor (DictationContext, @escaping @Sendable () async -> [String]) -> LiveTranscribing?
    /// Vocabulary hints from the target window, gathered off the main actor
    /// while the user speaks. Never awaited on the audio path: a hint that
    /// isn't ready when the recording ends is skipped rather than allowed to
    /// delay the words.
    private let screenTerms: @Sendable (DictationContext) async -> [String]
    /// Runs Silero VAD on the finished CAF before accepting a live transcript,
    /// matching the batch `SpeechGatedTranscriptionService` gate so live does
    /// not hallucinate text over background noise.
    private let shouldDiscardAsNoSpeech: @Sendable (URL) async -> Bool
    /// Maximum wait a live handshake gives screen hints before connecting with
    /// Dictionary-only vocabulary. Audio buffers in the ring meanwhile.
    static let liveScreenTermsGrace: TimeInterval = 0.25

    private var screenTermsTask: Task<[String], Never>?

    public init(
        audioFactory: @escaping @MainActor () -> AudioCapturing,
        transcription: TranscriptionServicing,
        insertion: TextInserting,
        contextProvider: @escaping @MainActor () -> DictationContext = { DictationContext() },
        now: @escaping () -> Date = Date.init,
        noiseHandlingEnabled: @escaping @MainActor () -> Bool = { SettingsStore().experimentalNoiseHandling },
        currentProvider: @escaping @MainActor () -> SettingsStore.TranscriptionProvider? = { SettingsStore().selectedProvider },
        couldHaveBeenSaid: @escaping @MainActor (String) -> Bool = { SettingsStore().spokenLanguages.couldHaveWritten($0) },
        secureInputActive: @escaping @MainActor () -> Bool = { SecureInput.isActive },
        cueWaitsForAudio: @escaping @MainActor () -> Bool = { FirstBufferWatchdog.cueWaitsForAudio() },
        makeLiveSession: @escaping @MainActor (DictationContext, @escaping @Sendable () async -> [String]) -> LiveTranscribing? = { _, _ in nil },
        screenTerms: @escaping @Sendable (DictationContext) async -> [String] = { _ in [] },
        shouldDiscardAsNoSpeech: @escaping @Sendable (URL) async -> Bool = { _ in false }
    ) {
        self.audioFactory = audioFactory
        self.transcription = transcription
        self.insertion = insertion
        self.contextProvider = contextProvider
        self.now = now
        self.noiseHandlingEnabled = noiseHandlingEnabled
        self.currentProvider = currentProvider
        self.couldHaveBeenSaid = couldHaveBeenSaid
        self.makeLiveSession = makeLiveSession
        self.secureInputActive = secureInputActive
        self.shouldCueWaitForAudio = cueWaitsForAudio
        self.screenTerms = screenTerms
        self.shouldDiscardAsNoSpeech = shouldDiscardAsNoSpeech
    }

    // MARK: - Hotkey entry point

    // Positive numbers belong to physical presses. UI starts need distinct
    // identities too, so a queued external Esc cannot cancel a later session.
    private var externalPress = 0
    private var capturePress: Int?
    public var onHotkeyState: ((_ cancelPress: Int?, _ endedPress: Int?) -> Void)?

    static let coachTip = "Hold to talk · tap Space while holding for hands-free"

    /// Returns whether the intent was ACCEPTED — a refused .begin (secure field,
    /// session already active) must reach the hotkey grammar, or a Space-lock on
    /// the refused session strands it in .locked and eats the next dictation.
    @discardableResult
    public func handle(_ intent: HotkeyIntent, press: Int? = nil) -> Bool {
        if let press {
            if intent == .begin {
                // A UI recording already owns the mic. Keep classifying the
                // press so a chord, tap or hold retains its normal timing.
                if !HotkeySessionSync.shouldResetGrammar(afterRefusedBeginIn: state, handsFreePending: isHandsFreePending) {
                    capturePress = press
                    return true
                }
            } else if intent == .cancel && press == externalPress {
                return handle(.cancel)
            } else if press != capturePress {
                if intent == .finalize {
                    // A locked down-edge may already have been classified at
                    // capture end. Starting here would have no matching up.
                    switch state {
                    case .warming, .recording: break
                    case .finalizing, .transcribing, .inserting: coachingHint = Self.busyHint(for: state)
                    default: coachingHint = "Recording already ended — press again to dictate"
                    }
                }
                return false
            } else if intent == .lockIn && (isHandsFreePending || state == .recording(locked: true)) {
                return handle(.finalize)
            }
        }
        switch intent {
        case .begin:
            return beginSession(press: press)
        case .lockIn:
            // Engine start is deferred a tick (and Bluetooth mics take longer):
            // a lock arriving during warming must not be dropped — latch it and
            // apply the moment the engine reports started.
            if state == .warming {
                pendingLockIn = true
                return true
            }
            return apply(.lockIn)
        case .finalize:
            finalizeSession()
            return true
        case .cancel:
            cancelSession(hint: nil)
            return true
        case .shortTapHint:
            handleInterrupt(hint: Self.coachTip, kind: "short tap")
            return true
        case .abortAccidental:
            handleInterrupt(hint: nil, kind: "accidental chord")
            return true
        }
    }

    /// Context-sensitive handling for both quick taps and accidental chords:
    /// a tap/chord must NEVER destroy someone else's hands-free or in-flight session.
    private func handleInterrupt(hint: String?, kind: String) {
        switch state {
        case .recording(locked: true):
            finalizeSession()
        case .warming where pendingLockIn:
            finalizeSession()
        case .warming, .recording:
            cancelSession(hint: hint)
        case .finalizing, .transcribing, .inserting:
            Log.session.info("\(kind, privacy: .public) ignored — session in flight")
        default:
            if let hint { coachingHint = hint }
        }
    }

    // MARK: - Sleep

    public private(set) var queuedForSleep = false
    private var asleep = false
    public var canStartWork: Bool { !asleep && !isTerminating }
    /// Also invalidates a menu action that hasn't reached its task yet.
    public private(set) var deliveryGeneration = 0

    private func interruptDelivery() {
        deliveryGeneration &+= 1
        manualPaste?.cancel()
        partialPump?.cancel()
        partialTranscript = ""
        liveCorrection = nil
        // A reply already on the way is still valuable. Cancel only the
        // desktop steps, including a clipboard promise and delayed Return.
        if state == .inserting { inFlightTask?.cancel() }
    }

    /// A dictation interrupted by sleep belongs in History. Even a wake
    /// before the audio drain finishes must never turn it into a paste.
    public func prepareForSleep() {
        asleep = true
        retryQueue?.pauseForSleep()
        interruptDelivery()
        switch state {
        case .warming, .recording:
            session?.saveForWake = true
            finalizeSession(microphoneIsLive: false)
        case .finalizing, .transcribing, .inserting:
            session?.saveForWake = true
        default:
            break
        }
    }

    public func didWake() {
        guard !isTerminating else { return }
        asleep = false
        retryQueue?.releaseSleepRecordings()
    }

    // MARK: - Termination

    /// True while quitting now would strand audio: a live engine whose CAF is
    /// still open, or a stop/meta write that has not landed yet. A session that
    /// is already transcribing is not one — its meta says .recorded on disk.
    public var needsTerminationGrace: Bool {
        capture != nil || !pendingTeardowns.isEmpty
    }

    /// Close admission before the app schedules its asynchronous teardown.
    public func beginTermination() {
        isTerminating = true
        retryQueue?.closeAdmission()
        interruptDelivery()
    }

    /// Cmd-Q mid-dictation. Stops capture, closes the CAF and persists meta, then
    /// returns WITHOUT waiting on the network: RecoveryScanner transcribes the
    /// .recorded session at next launch (F14). The caller owns the hard timeout.
    public func prepareForTermination() async {
        beginTermination()
        switch state {
        case .warming, .recording:
            Log.session.info("terminating — finalizing active dictation")
            finalizeSession()
        default:
            break
        }
        while let teardown = pendingTeardowns.values.first {
            await teardown.value
        }
    }

    // MARK: - Session lifecycle

    @discardableResult
    private func beginSession(press: Int?) -> Bool {
        guard !asleep else { return false }
        guard !isTerminating else {
            coachingHint = "Can’t start dictation while quitting"
            return false
        }
        guard state.isAtRest else {
            Log.session.info("begin ignored: session already active (\(String(describing: self.state), privacy: .public))")
            // Say so. This used to return silently: no earcon, no notice, no
            // History row — the user spoke a whole sentence into a dictation
            // that was never recording, and nothing anywhere said why. §2 of
            // product-reliability forbids exactly that.
            coachingHint = Self.busyHint(for: state)
            return false
        }
        guard let provider = currentProvider() else {
            coachingHint = "Choose a service in Settings → Transcription"
            return false
        }
        // F18: never record over a secure input field.
        if secureInputActive() {
            // Name the app holding it and say what to do. The flag is SYSTEM-WIDE,
            // so the culprit is usually not the window the user is looking at —
            // "secure input is on" alone reads as "Jot is broken", especially
            // during onboarding where a stuck loginwindow flag is common.
            if let holder = SecureInput.holder() {
                coachingHint = "\(holder.name) has secure input on. \(SecureInput.advice(forHolder: holder.name))"
                Log.session.info("begin refused: secure input held by \(holder.name, privacy: .public) (pid \(holder.pid))")
            } else {
                coachingHint = "Can't dictate here — another app has secure input on"
                Log.session.info("begin refused: secure input active, holder unknown")
            }
            return false
        }
        queuedForSleep = false
        capturePress = press
        externalPress -= 1
        coachingHint = nil
        pendingLockIn = false // never inherit a stale latch from a dead session
        cueWaitsForAudio = shouldCueWaitForAudio()
        // The machine takes a terminal state straight to `.warming`, so there
        // is no longer an assignment here reaching around it.
        apply(.hotkeyBegin)

        let id = UUID()
        let startedAt = now()
        do {
            let folder = try FileLayout.makeSessionFolder(id: id, now: startedAt)
            var meta = SessionMeta(id: id, startedAt: startedAt, status: .recording)
            meta.runID = SessionMeta.currentRunID
            meta.requiresRecoveryPermit = true
            SessionMeta.setRecoveryPermit(true, in: folder)
            var context = contextProvider()
            context.select(provider)
            meta.targetAppBundleID = context.targetAppBundleID
            meta.targetAppName = context.targetAppName
            meta.bind(to: context)
            meta.write(to: folder)
            session = Session(id: id, folder: folder, startedAt: startedAt, context: context, meta: meta)
            onSessionBegan?(id, context.targetAppBundleID)
            screenTermsTask?.cancel()
            screenTermsTask = Task { [weak self, screenTerms] () -> [String] in
                let terms = await screenTerms(context)
                guard let self, !terms.isEmpty, self.session?.id == id else { return terms }
                self.session?.context.screenTerms = terms
                return terms
            }

            noiseFloor = NoiseFloorEstimator()
            // Reset with it. A stale level from the PREVIOUS dictation reads as
            // "still speaking" at key-up, so a blip after a loud sentence held
            // finalization for the whole trailingCaptureCap before anything new
            // had been metered.
            latestLevel = 0
            noiseHandlingActive = noiseHandlingEnabled()

            let capture = audioFactory()
            self.capture = capture
            // Session-guarded. An engine that is still DRAINING for the
            // previous session keeps metering, and
            // `stop()` never clears its level callback: a quiet release and
            // re-press inside that ~160 ms window fed session A's tail into
            // session B's room estimate — the numbers written into B's
            // meta.json and used for its silence-discard, `roseAboveRoom` and
            // `tooNoisy` decisions. The C# port already guarded this.
            capture.onLevel = { [weak self, weak capture] level in
                Task { @MainActor [weak self] in
                    guard let self, self.session?.id == id else { return }
                    if self.hearing != id {
                        self.hearing = id
                        self.onFirstAudio?()
                    }
                    // Past key-up the engine is let go but still draining: its
                    // last levels belong in this session's room estimate, which
                    // needs eight of them, and no longer on the meter.
                    self.ingestLevel(level, updatingMeter: capture != nil && self.capture === capture)
                }
            }
            capture.onDeviceChange = { [weak self] message in
                Log.audio.info("device change surfaced: \(message, privacy: .public)")
                // Mid-recording mic switch must be VISIBLE — an AirPods
                // auto-connect changes what's being recorded (production pass 2).
                Task { @MainActor [weak self] in
                    if let self, self.session?.id == id, case .recording = self.state {
                        self.coachingHint = message
                    }
                }
            }
            // Identity-guarded: an engine still stopping for the PREVIOUS session
            // must not be able to finalize this one.
            capture.onWriteFailure = { [weak self, weak capture] in
                Task { @MainActor [weak self] in
                    guard let self, let capture, self.capture === capture else { return }
                    self.abortRecording(
                        errorCode: "disk_write",
                        hint: "Disk problem — dictating what was captured",
                        log: "sustained CAF write failures — finalizing with what we have (F22)"
                    )
                }
            }
            capture.onEngineDied = { [weak self, weak capture] message in
                Task { @MainActor [weak self] in
                    guard let self, let capture, self.capture === capture else { return }
                    self.abortRecording(
                        errorCode: "engine_died",
                        hint: "\(message) — dictating what was captured",
                        log: "audio engine died mid-recording (\(message)) — finalizing with what we have"
                    )
                }
            }
            // Prewarm-on-keydown: engine starts before grammar classification so
            // t=0 audio is never lost (VoiceInk #687 is the canonical race).
            // Deferred ONE runloop turn: engine.start() blocks the main thread
            // (hundreds of ms on a Bluetooth mic renegotiating into headset
            // mode), and the pill cannot paint until this function returns —
            // the key press must be acknowledged instantly (dogfood).
            Task { @MainActor [weak self] in
                self?.startCaptureIfStillWarming(capture, sessionID: id, folder: folder)
            }
            return true
        } catch {
            // The only throw in here is the session folder: a full or read-only
            // volume. "Mic didn't start" would send the user after the wrong
            // problem (F22).
            Log.session.error("session folder could not be created: \(error)")
            // No new folder exists. A previous cancelled session may still
            // be draining, and only its own stop can decide whether to keep it.
            apply(.engineFailed(.storage))
            capture = nil
            self.session = nil
            return false
        }
    }

    /// The deferred half of beginSession. The session may already be gone by
    /// the time this runs (Esc during warming, a blip release) — starting the
    /// mic for a dead session would record with no session to own the audio.
    private func startCaptureIfStillWarming(_ capture: AudioCapturing, sessionID: UUID, folder: URL) {
        guard session?.id == sessionID, let context = session?.context,
              let provider = context.provider, self.capture === capture, state == .warming else {
            Log.audio.info("engine start skipped — session moved on before the mic came up")
            return
        }
        do {
            // Latched once, here: the user flipping the setting mid-dictation
            // must not produce a recording that is half streamed and half not.
            let termsTask = screenTermsTask
            let allowLive = context.authorizationIsCurrent
                && (provider.isOnDevice || retryQueue?.isOnline != false)
            let live = !allowLive ? nil : makeLiveSession(context) {
                guard let termsTask else { return [] }
                return await Self.boundedScreenTerms(from: termsTask, timeout: Self.liveScreenTermsGrace)
            }
            liveSession = live
            liveActiveForSession = live != nil

            var sink: (@Sendable (Data) -> Void)?
            if let live {
                sink = { [weak live] pcm in live?.enqueue(pcm) }
                // Deliberately not awaited. Key-down must not wait on a socket —
                // a slow handshake would delay the mic, which is the one thing
                // that actually loses words. Audio accumulates in the ring
                // meanwhile, and a handshake that never lands simply means
                // finish() returns nil and the upload runs as it always has.
                partialPump?.cancel()
                partialPump = Task { [weak self] in
                    for await text in live.partials {
                        guard let self else { return }
                        // Late partials from a session the user already ended
                        // must not paint over the next one — same stale-session
                        // guard the transcript completion paths use.
                        guard self.session?.id == sessionID, self.liveCorrection == nil,
                              self.session?.saveForWake == false, self.canStartWork else { return }
                        self.lastInterim = text
                        self.partialTranscript = text
                    }
                }
                Task { [weak self] in
                    do { try await live.begin() } catch {
                        Log.transcription.info("live session did not open (\(error)) — this dictation uploads instead")
                        // Only for the session that opened it. A handshake can
                        // fail after its session ended (Esc, a blip) and the
                        // next one has latched its own live socket — switching
                        // that one off would upload a stream that was fine.
                        await MainActor.run {
                            guard let self, self.session?.id == sessionID else { return }
                            self.liveActiveForSession = false
                        }
                    }
                }
            }
            try capture.start(writingTo: FileLayout.audioCAF(in: folder), pcmSink: sink)
            apply(.engineStarted)
            if pendingLockIn {
                pendingLockIn = false
                apply(.lockIn)
            }
            startCapTimers()
        } catch {
            Log.audio.error("audio engine failed to start: \(error)")
            // Honest failure taxonomy: "Mic didn't start" is wrong advice on a
            // Mac with no input device at all. And zero frames were captured, so
            // there is NOTHING to store — a "Failed" History row with a dead-end
            // Retry would be a lie (blip/discard doctrine).
            let failure: DictationFailure =
                (error as? AudioCaptureEngine.CaptureError) == .noInputDevice ? .noMicrophone : .audio
            discardArtifacts(of: session)
            apply(.engineFailed(failure))
            // Release the failed engine + its open CAF handle (audit L19).
            // Tracked like every other teardown, so `needsTerminationGrace` is
            // honest while the handle is still open: quitting in this window
            // used to be reported as safe. The CAF's folder is already
            // unlinked on macOS, but the C# port has to route the same release
            // through its teardown tracking because Windows cannot delete a
            // file that is still open — one rule, both platforms.
            if let failed = self.capture {
                trackTeardown { _ = await failed.stop() }
            }
            self.capture = nil
            self.session = nil
        }
    }

    // MARK: - Recording cap (F20) & disk failure (F22)

    private func startCapTimers() {
        capWarnTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.recordingWarnSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                if case .recording = self?.state {
                    self?.coachingHint = "One minute left — 10-minute limit"
                }
            }
        }
        capStopTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.recordingCapSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, case .recording = self.state else { return }
                Log.session.info("recording cap reached — finalizing")
                self.finalizeSession()
            }
        }
    }

    private func stopCapTimers() {
        capWarnTask?.cancel(); capWarnTask = nil
        capStopTask?.cancel(); capStopTask = nil
    }

    /// Disk write failure or unrecoverable engine death: finalize loudly with
    /// whatever audio was already captured rather than silently dropping words.
    private func abortRecording(errorCode: String, hint: String, log: String) {
        guard case .recording = state else { return }
        Log.audio.error("\(log, privacy: .public)")
        updateMeta { $0.errorCode = errorCode }
        coachingHint = hint
        finalizeSession(microphoneIsLive: false)
    }

    /// The ONE place levels enter the coordinator.
    ///
    /// `captureTrailingSpeech` reassigns `capture.onLevel`, replacing the closure
    /// installed at session start. Both paths must feed the estimator or it
    /// starves in exactly the window that needs it most — the moment after key-up
    /// when we are deciding whether the user is still talking.
    private func ingestLevel(_ level: Float, updatingMeter: Bool) {
        if updatingMeter { micLevel = AudioLevelCurve.meter(level) }
        latestLevel = level
        latestLevelAt = DispatchTime.now()
        noiseFloor.ingest(level: level)
    }

    /// The level below which the user has stopped talking.
    ///
    /// Absolute by default. With the experiment on it rises to sit just above a
    /// loud room — but only UPWARD from the absolute threshold, and only when the
    /// session has proved it can tell speech from the room at all. Without that
    /// separation the energy signal is not trustworthy, so we keep today's
    /// behaviour and pay the full cap rather than risk clipping a word.
    private func currentTrailingThreshold() -> Float {
        guard noiseHandlingActive,
              let floorDB = noiseFloor.floorDB,
              let snr = noiseFloor.measuredSNR,
              snr >= Self.trailingTrustSNR
        else { return Self.trailingSpeechThreshold }
        let targetDB = floorDB + Self.trailingFloorMarginDB
        let relative = AudioLevelCurve.level(fromRMS: Float(pow(10, targetDB / 20)))
        return min(Self.trailingRelativeCap, max(Self.trailingSpeechThreshold, relative))
    }

    /// `microphoneIsLive` is false when capture itself broke: there is no more
    /// speech to wait for, whatever the last level said.
    private func finalizeSession(microphoneIsLive: Bool = true) {
        guard let sessionID = session?.id else { return }
        // The machine decides first; side effects only on an ACCEPTED finalize
        // (same pattern as cancelSession, audit #10). A second stop while a
        // session is in flight must not stop capture or clobber meta.
        guard apply(.finalize) else { return }
        stopCapTimers()
        // Hand the engine off and release it immediately: stop() now drains the
        // HAL's in-flight buffer (~50ms mean of real speech) and tears the graph
        // down — tens to hundreds of ms that must not freeze the main actor. The
        // pill is already showing .finalizing, so the wait is visually covered.
        let engine = capture
        capture = nil
        // Quitting: the user chose to stop, and the clock is the app's grace window.
        let wasSpeaking = microphoneIsLive && !isTerminating && latestLevel >= currentTrailingThreshold()
        micLevel = 0
        // The stop is its own task so an Esc landing mid-drain can await the same
        // result (see cancelSession) rather than guess a duration of zero.
        let stop = Task { @MainActor [weak self] () -> AudioCaptureResult in
            if wasSpeaking, let engine {
                await self?.captureTrailingSpeech(from: engine, sessionID: sessionID)
            }
            return await engine?.stop() ?? AudioCaptureResult(framesWritten: 0, durationSeconds: 0)
        }
        pendingStop = (sessionID, stop)
        trackTeardown { [weak self] in
            let result = await stop.value
            self?.completeFinalize(sessionID: sessionID, result: result)
        }
    }

    /// Runs a continuation that outlives the state change, holding a handle on
    /// it until it finishes (see `pendingTeardowns`).
    private func trackTeardown(_ work: @escaping @MainActor () async -> Void) {
        let token = UUID()
        pendingTeardowns[token] = Task { @MainActor [weak self] in
            await work()
            self?.pendingTeardowns[token] = nil
        }
    }

    /// Keep the mic open past key-up until the user actually stops talking.
    /// Returns as soon as they're quiet — capped so it can never hang.
    private func captureTrailingSpeech(from engine: AudioCapturing, sessionID: UUID) async {
        // Real elapsed time, not the injectable session clock: this is about how
        // long actual audio keeps arriving.
        let start = DispatchTime.now()
        func elapsed(since mark: DispatchTime) -> TimeInterval {
            Double(DispatchTime.now().uptimeNanoseconds - mark.uptimeNanoseconds) / 1_000_000_000
        }
        var quietSince: DispatchTime?
        // The engine keeps reporting levels after key-up; watch them directly.
        engine.onLevel = { [weak self] level in
            // updatingMeter: false — the pill already shows .finalizing; this is
            // about hearing whether they are still talking, not drawing bars.
            Task { @MainActor [weak self] in
                // Session-guarded, like the closure this replaces: `stop()`
                // never clears it, so after an Esc and a fresh press this
                // engine's draining tail would feed the NEXT session's room
                // estimate and its silence and noise decisions.
                guard let self, self.session?.id == sessionID, self.state == .finalizing else { return }
                self.ingestLevel(level, updatingMeter: false)
            }
        }
        while elapsed(since: start) < Self.trailingCaptureCap {
            try? await Task.sleep(nanoseconds: 60_000_000)
            // Esc while we wait: the user is done, whatever the meter says —
            // close the mic now rather than hold it open for a cancelled session.
            guard session?.id == sessionID, state == .finalizing, !isTerminating else { break }
            if latestLevel < currentTrailingThreshold() || elapsed(since: latestLevelAt) > Self.levelGoesStaleAfter {
                let since = quietSince ?? DispatchTime.now()
                quietSince = since
                if elapsed(since: since) >= Self.trailingQuietToStop { break }
            } else {
                quietSince = nil
            }
        }
        let carried = elapsed(since: start)
        Log.audio.info("carried capture \(carried * 1000, format: .fixed(precision: 0))ms past key-up — you were still talking")
    }

    private func completeFinalize(sessionID: UUID, result: AudioCaptureResult) {
        if pendingStop?.sessionID == sessionID { pendingStop = nil }
        // Stale-continuation guard. An Esc during the drain moves the state to
        // .cancelled (terminal), which lets the next key press start session B
        // before this runs — unguarded, A's duration and status were written
        // into B's meta and A's audio was uploaded and typed while B was still
        // recording. A's own bookkeeping belongs to the cancel path.
        guard var session, session.id == sessionID, state == .finalizing else {
            Log.session.info("finalize completion dropped — its session already ended")
            return
        }

        let heldFor = now().timeIntervalSince(session.startedAt)
        guard result.framesWritten > 0 else {
            if heldFor < Self.blipHoldThreshold {
                // Accidental blip: released before the first buffer landed. Not an
                // error — and not worth storing (pill feedback only).
                discardAsSilence()
                return
            }
            // Zero frames = nothing a Retry could ever transcribe. Show the
            // error in the pill, store no dead-end row (blip/discard doctrine).
            discardArtifacts(of: session)
            apply(.noAudioCaptured)
            self.session = nil
            return
        }
        // Only meaningful together: a peak with no floor to compare it against
        // says nothing about the room, and would read as a measurement.
        let roomFloorDB = noiseFloor.floorDB
        let speechPeakDB = roomFloorDB == nil ? nil : noiseFloor.peakDB
        let separation = noiseFloor.measuredSNR
        session.peakLevel = result.peakLevel
        session.lostOpeningAudio = result.lostOpening(cueWaitedForAudio: cueWaitsForAudio)
        session.peakIsTrustworthy = result.peakIsTrustworthy
        session.roseAboveRoom = separation.map { $0 >= Self.discardSNRThreshold } ?? false
        self.session = session
        updateMeta {
            $0.status = .recorded
            $0.audioDurationSeconds = result.durationSeconds
            $0.gapMarkers = result.gapMarkers
            // Recorded unconditionally — this is the data that will calibrate the
            // thresholds, and it has to exist before the behaviour that uses it.
            $0.noiseFloorDBFS = roomFloorDB
            $0.speechPeakDBFS = speechPeakDB
        }
        if let roomFloorDB, let speechPeakDB, let separation {
            Log.audio.info("room \(roomFloorDB, format: .fixed(precision: 1))dBFS, speech \(speechPeakDB, format: .fixed(precision: 1))dBFS, separation \(separation, format: .fixed(precision: 1))dB\(self.noiseHandlingActive ? " [experiment on]" : "")")
        }

        // Micro-clips can't contain a word — classify locally, never upload
        // (the API errors on them, which used to surface as Failed).
        guard result.durationSeconds >= Self.minimumSendableDuration else {
            // A long hold that left almost nothing AND a gap marker: the mic
            // dropped out. "Didn't catch any speech" would blame the user.
            if session.lostOpeningAudio || (heldFor >= Self.blipHoldThreshold && !result.gapMarkers.isEmpty) {
                discardArtifacts(of: session)
                apply(.noAudioCaptured)
                self.session = nil
                return
            }
            discardAsSilence()
            return
        }
        // Digital silence (muted mic, zero input volume) can't transcribe either:
        // the peak gate that already classifies the FAILURE response also decides
        // BEFORE upload — two pointless API round-trips per muted attempt
        // (production pass 2 P1 #29). Whisper-quiet speech peaks well above this.
        //
        // Three further clauses, all of which can only ever PREVENT a discard:
        //  - unmeasured loudness ⇒ upload. A wasted round-trip costs a fraction of
        //    a cent; a discarded session costs the user's words.
        //  - an unmeasured room ⇒ upload too, for the same reason.
        //  - a quiet absolute peak that still rose clearly above the room is
        //    someone speaking softly in a quiet place, not a dead mic.
        // failTranscription re-reads the same evidence, so an empty answer on a
        // clip uploaded because its loudness was unmeasured, or because it rose
        // above the room, is never "silence". (An unmeasured ROOM with a quiet,
        // measured peak is: there, the model's empty answer is the tiebreaker.)
        if !result.peakIsTrustworthy {
            Log.audio.info("peak unmeasured — uploading rather than guessing silence")
        } else if result.peakLevel < Self.silencePeakThreshold, separation != nil, !session.roseAboveRoom {
            discardUnsent(session)
            return
        } else if let separation, separation < Self.flatSeparationDB,
                  AudioLevelCurve.dBFS(fromLevel: result.peakLevel) < Self.flatPeakDBFS {
            Log.audio.info("nothing rose above the room — not sending it")
            discardUnsent(session)
            return
        }
        // Quitting: meta already says .recorded and the CAF is closed, which is
        // everything RecoveryScanner needs. An upload now would race the process
        // exit, and its insertion would land in whatever app is frontmost.
        guard !isTerminating else {
            Log.session.info("terminating — recording saved; it is transcribed at next launch")
            return
        }
        guard apply(.audioFinalized) else { return }
        guard mayStartTranscription(sessionID) else { return }

        let finalizeStartedAt = Date()
        inFlightTask = Task { [weak self] in
            guard let self, !Task.isCancelled, self.mayStartTranscription(sessionID) else { return }
            var generation: Int?
            do {
                // Live first, when it is on. Inside this task on purpose: Esc
                // cancels inFlightTask, so a live finish outside it would be
                // invisible to cancellation and keep running after the user
                // gave up.
                if self.liveActiveForSession, let live = self.liveSession {
                    let liveResult = await live.finish(
                        deadline: TimeoutPolicy.liveFinal,
                        framesWritten: result.framesWritten
                    )
                    guard !Task.isCancelled else { return }
                    guard self.ownsRecording(sessionID) else { return }
                    if let liveResult, liveResult.rawTranscript.isEmpty {
                        // SMART cleared the text. Never paste an empty string
                        // over a selection or discard the recording.
                        self.updateMeta {
                            $0.status = .failed
                            $0.errorCode = "voiceEditCleared"
                            $0.errorMessage = "Voice editing cleared the transcript. Retry with Smart transcription off to recover the spoken words."
                        }
                        self.apply(.transcriptFailed(.validation))
                        self.session = nil
                        return
                    }
                    if let liveResult, self.couldHaveBeenSaid(liveResult.rawTranscript) {
                        // Speech gate (Silero VAD) applies to live too: a hold
                        // over background noise must not hallucinate straight
                        // to the cursor.
                        let cafURL = FileLayout.audioCAF(in: session.folder)
                        if await self.shouldDiscardAsNoSpeech(cafURL) {
                            guard !Task.isCancelled, self.ownsRecording(sessionID) else { return }
                            // Neither signal is conclusive here. Revoke the
                            // independent permit before the metadata write so
                            // a refused replacement cannot cause a new upload.
                            SessionMeta.setRecoveryPermit(false, in: session.folder)
                            self.updateMeta {
                                $0.status = .failed
                                $0.errorCode = TranscriptionError.noSpeech.errorCode
                            }
                            self.lastSilenceReason = .disputed
                            self.apply(.silenceOnly)
                            self.session = nil
                            return
                        }
                        guard !Task.isCancelled else { return }
                        if self.deliveryAllowed {
                            self.partialTranscript = liveResult.cleanedTranscript
                            self.liveCorrection = TranscriptDiff.Correction(
                                verbatim: self.lastInterim, cleaned: liveResult.cleanedTranscript
                            )
                        }
                        await self.completeTranscription(
                            sessionID: sessionID, outcome: liveResult, startedAt: finalizeStartedAt
                        )
                        return
                    }
                    // nil means the stream was not clean — dropped audio, a dead
                    // socket, no final in time. The CAF has been accumulating the
                    // whole time, so this costs latency and nothing else.
                    if live.usedWindowedDecoder {
                        self.session?.context.skipParakeetBoost = true
                    }
                    Log.transcription.info("live result unusable — transcribing the recording instead")
                }
                // Re-read the live session's context rather than the stale value
                // copy captured before `live.finish()`, so screen hints that
                // arrived during recording or live fallback still ride along.
                guard self.mayStartTranscription(sessionID), let latestContext = self.session?.context else { return }
                generation = self.retryQueue?.connectionGeneration
                if latestContext.provider?.isOnDevice == false, self.retryQueue?.isOnline == false {
                    throw TranscriptionError.offline
                }
                let outcome = try await self.transcription.transcribe(
                    audioURL: FileLayout.audioCAF(in: session.folder),
                    durationSeconds: result.durationSeconds,
                    context: latestContext
                )
                guard !Task.isCancelled else { return }
                await self.completeTranscription(sessionID: sessionID, outcome: outcome, startedAt: finalizeStartedAt)
            } catch {
                guard !Task.isCancelled else { return }
                await self.failTranscription(sessionID: sessionID, error: error, generation: generation)
            }
        }
    }

    private var deliveryAllowed: Bool { canStartWork && session?.saveForWake == false }

    /// A removed recording can never regain an index row through a late
    /// reply. A write refusal in an existing folder still needs the index.
    private func ownsRecording(_ id: UUID) -> Bool {
        guard let current = session, current.id == id, state == .transcribing else { return false }
        guard currentRecording(current) != nil else {
            session = nil
            apply(.cancel)
            return false
        }
        return true
    }

    private func currentRecording(_ original: Session) -> Session? {
        guard FileManager.default.fileExists(atPath: original.folder.path) else { return nil }
        switch SessionMeta.readOrFail(from: original.folder) {
        case .success(let saved):
            guard saved.id == original.id, saved.supportsUpdates else { return nil }
            var current = original
            if saved.containsWords { current.meta = saved }
            return current
        case .failure(.missing):
            // The very first save can fail in a folder we just created.
            return original
        case .failure:
            // Unlike crash recovery, this writer cannot assume an
            // undecodable replacement belongs to the session it started.
            return nil
        }
    }

    private func mayStartTranscription(_ id: UUID) -> Bool {
        guard ownsRecording(id) else { return false }
        guard !isTerminating else {
            // The closed recording already belongs to launch recovery.
            session = nil
            apply(.queuedForRetry)
            return false
        }
        guard deliveryAllowed else {
            retryQueue?.holdForWake(id)
            updateMeta { $0.status = .queuedForRetry; $0.errorCode = "sleep" }
            queuedForSleep = true
            apply(.queuedForRetry)
            session = nil
            if !asleep { retryQueue?.releaseSleepRecordings() }
            return false
        }
        return true
    }

    private func completeTranscription(sessionID: UUID, outcome: TranscriptionResult, startedAt: Date) async {
        guard ownsRecording(sessionID) else { return }
        updateMeta {
            $0.rawTranscript = outcome.rawTranscript
            $0.cleanedTranscript = outcome.cleanedTranscript
            $0.modelID = outcome.modelID
            if outcome.isPartial { $0.errorCode = SessionMeta.partialTranscriptCode }
            $0.status = .transcribing
        }
        guard apply(.transcriptReady) else { return }

        // An initial route change alone is harmless. Losing actual input at
        // the same timestamp must inhibit automatic Return.
        let droppedOut = session.map { session in
            session.lostOpeningAudio || session.meta.gapMarkers.contains { $0 > 0 }
                || ["engine_died", "disk_write"].contains(session.meta.errorCode)
        } ?? false
        let missing: MissingWords? = outcome.isPartial ? .modelStoppedEarly : droppedOut ? .microphoneDroppedOut : nil
        // Text with a hole in it is never sent on: the user reads it first.
        let insertionOutcome: InsertionOutcome
        if deliveryAllowed, let session {
            insertionOutcome = await insertion.insert(
                outcome.cleanedTranscript, context: session.context, allowSubmit: missing == nil
            )
        } else {
            insertionOutcome = .frontmostChanged
        }
        // History was editable during insertion. Keep its latest words, or
        // our first copy if the transcript write failed. Deletion wins.
        guard let current = session, current.id == sessionID else { return }
        let interrupted = !deliveryAllowed
        session = currentRecording(current)
        // A deletion or replacement prevents the receipt write, but it
        // cannot undo an insertion that already reached the editor.
        let pipelineSeconds = Date().timeIntervalSince(startedAt)
        switch insertionOutcome {
        case .inserted:
            insertedWordCount = session == nil ? nil : outcome.cleanedTranscript.split(whereSeparator: \.isWhitespace).count
            updateMeta { $0.status = .inserted; $0.pipelineSeconds = pipelineSeconds }
            apply(.inserted)
        case .frontmostChanged:
            updateMeta { $0.status = interrupted ? .recovered : .awaitingChip; $0.pipelineSeconds = pipelineSeconds }
            apply(.frontmostChangedAwaitingChip)
        case .fellBackToClipboard:
            updateMeta { $0.status = .copiedToClipboard; $0.pipelineSeconds = pipelineSeconds }
            apply(.insertionFellBackToClipboard)
        case .blockedSecureField:
            updateMeta { $0.status = .heldSecure; $0.pipelineSeconds = pipelineSeconds }
            apply(.insertionBlockedSecure)
        }
        if !interrupted {
            lastDelivery = session.map { ($0.id, $0.folder, $0.transcriptSaved ? nil : $0.meta.cleanedTranscript) }
            if session != nil, insertionOutcome == .inserted { onInserted?(outcome.cleanedTranscript) }
        }
        session = nil
        if let missing { onWordsMissing?(missing) }
    }

    private func failTranscription(sessionID: UUID, error: Error, generation: Int? = nil) async {
        guard ownsRecording(sessionID) else { return }
        // The speech detector heard no speech, so nothing was sent. It is the
        // authority on that question — the energy heuristics below exist only
        // because, without it, loudness was all we had — so this needs no
        // tiebreaker: discard quietly, the same as a micro-clip or a muted
        // microphone. The detector only ever says this when it ran and
        // succeeded (`SileroSpeechDetector` returns nil otherwise), so a
        // missing or broken model can never reach here.
        if case .some(.noSpeech) = error as? TranscriptionError {
            discardAsSilence()
            return
        }
        // Empty transcript: silence is judged by AUDIO ENERGY, not duration —
        // a long quiet hold is "no speech", never "Failed" (F9b; dogfood bug).
        // Speech energy present but no transcript = real failure, retryable (F9a).
        if case .some(.emptyTranscript) = error as? TranscriptionError {
            let peak = session?.peakLevel ?? 1.0
            let duration = session?.meta.audioDurationSeconds ?? 0
            // Judged on the SAME evidence that let the clip upload: one sent
            // because it rose above the room, or because its loudness was never
            // measured, is speech we failed to transcribe — the quiet absolute
            // peak alone must not now discard it as silence (F9a).
            let quietByEnergy = (session?.peakIsTrustworthy ?? true)
                && peak < Self.silencePeakThreshold
                && !(session?.roseAboveRoom ?? false)
            // Energy decides; the duration escape hatch only covers true blips —
            // a LOUD 1s "Hi!" with a dropped transcript is a real failure (F9a).
            if quietByEnergy || duration < GeminiTranscriptionService.secondChanceMinimum {
                discardAsSilence()
                return
            }
            // Loud room, nothing rising above it. The model is right that there is
            // no speech here, and calling it a failure hands the user an error
            // earcon, a red pill and a Retry that can never succeed — for the same
            // gesture that reads as a soft "didn't catch that" in a quiet room.
            // Classify honestly, but KEEP the recording: a high absolute peak means
            // we might be wrong, and Retry has to still exist when we are.
            if noiseHandlingActive,
               let snr = noiseFloor.measuredSNR,
               snr < Self.emptyTranscriptSNRThreshold {
                Log.audio.info("empty transcript with only \(snr, format: .fixed(precision: 1))dB above the room — no speech, not a failure")
                // NOT .silent: HistoryStore's visible filter ends with
                // `AND status != 'silent'`, and RetentionPolicy treats .silent as
                // purge-eligible — so a .silent row is invisible AND its audio is
                // deleted, while the pill says "saved to History". .failed is in
                // the visible set and gets a Retry button, and "tooNoisy" is not
                // in retryableRecords()'s auto-drain list, so nothing re-uploads
                // on its own.
                updateMeta { $0.status = .failed; $0.errorCode = "tooNoisy" }
                lastSilenceReason = .tooNoisy
                apply(.silenceOnly)
                session = nil
                return
            }
        }
        // Offline is not a failure — the audio queues and drains on reconnect (F1).
        if case .some(.offline) = error as? TranscriptionError {
            updateMeta { $0.status = .queuedForRetry; $0.errorCode = "offline" }
            apply(.queuedForRetry)
            session = nil
            if let generation { retryQueue?.didPark(sessionID, since: generation) }
            return
        }
        let transcriptionError = error as? TranscriptionError
        let failure = transcriptionError?.failure ?? .network
        let code = transcriptionError?.errorCode ?? "unknown"
        let detail = transcriptionError?.errorDetail
        updateMeta {
            $0.status = .failed
            $0.errorCode = code
            $0.errorMessage = detail
            $0.retryNotBefore = transcriptionError?.retryDate
            if transcriptionError == .rateLimitedDaily { $0.lastRetryAt = now() }
        }
        apply(.transcriptFailed(failure))
        session = nil
    }

    private func cancelSession(hint: String?) {
        // The machine decides first; side effects only on an ACCEPTED cancel
        // (audit finding #10 — a rejected cancel must not corrupt meta/session).
        guard apply(.cancel) else {
            coachingHint = hint
            return
        }
        inFlightTask?.cancel() // stop the network work too (audit L8)
        inFlightTask = nil
        micLevel = 0
        stopCapTimers()
        coachingHint = hint // feedback is immediate; the bookkeeping can wait
        guard let cancelled = session else { return }
        // Wall clock is the last resort only — keeping is the safe direction, and
        // every real path below has a measured duration.
        let heldFor = now().timeIntervalSince(cancelled.startedAt)

        // Teardown is async (it drains the HAL tail), so the keep-or-discard
        // decision — which needs the real recorded duration — completes after it.
        // The pill is already showing cancelled, so nothing visible waits.
        if let engine = capture {
            capture = nil
            trackTeardown { [weak self] in
                let result = await engine.stop()
                self?.completeCancel(cancelled, result: result, heldFor: heldFor)
            }
            return
        }
        // Esc while finalizing: the engine was already handed off and nothing is
        // persisted yet. Wait for the stop that is draining it.
        if let pending = pendingStop, pending.sessionID == cancelled.id {
            pendingStop = nil
            trackTeardown { [weak self] in
                let result = await pending.task.value
                self?.completeCancel(cancelled, result: result, heldFor: heldFor)
            }
            return
        }
        completeCancel(cancelled, result: nil, heldFor: heldFor)
    }

    /// Works on the snapshot taken at Esc, never on `self.session`: the stop it
    /// waited on can outlast the cancel, and by then the next key press may own
    /// `session` — reading it here discarded THAT session's folder and stranded it.
    private func completeCancel(_ cancelled: Session, result: AudioCaptureResult?, heldFor: TimeInterval) {
        // Post-finalize cancels have no live capture — fall back to the duration
        // finalizeSession already persisted, or Esc-during-transcription reads 0
        // and destroys a recording of ANY length (production pass 2, P0).
        let duration = result?.durationSeconds ?? cancelled.meta.audioDurationSeconds ?? heldFor
        let hasTranscript = cancelled.meta.rawTranscript != nil
        if hasTranscript || duration >= Self.cancelKeepThreshold {
            // Long cancels stay recoverable — History shows them with Retry.
            var meta = cancelled.meta
            meta.status = .cancelled
            meta.audioDurationSeconds = meta.audioDurationSeconds ?? duration
            meta.write(to: cancelled.folder)
            onSessionUpdate?(meta, cancelled.folder)
        } else {
            // Blips and short deliberate cancels leave no trace: the pill already
            // gave feedback in the moment; hidden audio is pure liability.
            discardArtifacts(of: cancelled)
        }
        if session?.id == cancelled.id { session = nil }
    }

    /// A clip too quiet to send. When its opening was lost, the silence is the
    /// microphone's: "didn't catch any speech" would blame the user.
    private func discardUnsent(_ session: Session) {
        guard session.lostOpeningAudio else { return discardAsSilence() }
        discardArtifacts(of: session)
        apply(.noAudioCaptured)
        self.session = nil
    }

    private func discardAsSilence() {
        lastSilenceReason = .noSpeech
        discardArtifacts(of: session)
        apply(.silenceOnly)
        session = nil
    }

    private func discardArtifacts(of session: Session?) {
        guard let session else { return }
        HistoryStore.discard(session.meta, in: session.folder)
        onSessionDiscard?(session.id)
    }

    // MARK: - Machine plumbing

    @discardableResult
    private func apply(_ event: DictationEvent) -> Bool {
        guard let next = DictationStateMachine.transition(state, on: event) else {
            Log.session.debug("ignored event \(String(describing: event), privacy: .public) in \(String(describing: self.state), privacy: .public)")
            return false
        }
        // Publish Esc only after the folder is safe from crash recovery. The
        // measured duration (and any short-clip discard) still waits for stop.
        if event == .cancel, let session {
            var pending = session.meta
            pending.status = .cancelled
            pending.errorCode = "cancel_pending"
            if !pending.write(to: session.folder) {
                SessionMeta.setRecoveryPermit(false, in: session.folder)
            }
        }
        // Publish to the tap synchronously, before delayed HUD observers.
        let ended = HotkeySessionSync.shouldEndGrammarSession(from: state, to: next, live: next)
        let cancel = DictationStateMachine.transition(next, on: .cancel) != nil
        onHotkeyState?(cancel ? externalPress : nil, ended ? capturePress : nil)
        if ended { capturePress = nil }
        if let request = session?.context.serviceRequest, let reply = ServiceReply(next) {
            onServiceReply?(request, reply)
        }
        state = next
        Log.session.info("state → \(String(describing: next), privacy: .public)")
        return true
    }

    private func updateMeta(_ mutate: (inout SessionMeta) -> Void) {
        guard var session else { return }
        mutate(&session.meta)
        if session.meta.write(to: session.folder), session.meta.cleanedTranscript != nil {
            session.transcriptSaved = true
        }
        self.session = session
        onSessionUpdate?(session.meta, session.folder)
    }

    /// Waits up to `timeout` for `task` without cancelling it: if the AX read
    /// is slow, the live socket connects with Dictionary-only terms while the
    /// task keeps running for any batch fallback.
    nonisolated private static func boundedScreenTerms(
        from task: Task<[String], Never>,
        timeout: TimeInterval
    ) async -> [String] {
        let gate = BoundedResult<[String]>()
        let waiter = Task {
            let terms = await task.value
            await gate.resolve(terms)
        }
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
            await gate.resolve([])
        }
        let result = await gate.wait()
        timer.cancel()
        waiter.cancel()
        return result
    }
}
