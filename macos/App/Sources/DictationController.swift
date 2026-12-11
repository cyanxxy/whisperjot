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
import ApplicationServices
import AVFoundation
import Combine
import JotCore

/// App-side glue: EventTapEngine → DictationCoordinator → pill HUD + earcons +
/// status item. All HUD timing lives here (experience spec is canonical).
@MainActor
final class DictationController {
    let coordinator: DictationCoordinator
    /// Idle-time capture-graph prewarming — the key press pays only start().
    private let warmEngines = WarmEnginePool()
    private let engine = EventTapEngine(key: .fn)
    /// The newest hotkey press whose intent has reached the coordinator; the
    /// grammar ignores a session-ended notice about any earlier one.
    private var latestPress = 0
    private let hud = PillHUDController()
    private let earcons = EarconPlayer()
    /// Auto-learn from the user's fixes (§4.3) — re-reads only what was just
    /// inserted ± 20 chars, off the main actor; never in the words' path.
    private let learning = EditLearningCoordinator(
        reader: AXReadBack(),
        learner: EditLearner(isOrdinaryWord: SystemLexicon.isOrdinaryWord)
    )
    private let transcriptionService: any TranscriptionServicing
    private let historyStore: HistoryStore?
    private var recoveryScanner: RecoveryScanner?
    private var retryQueue: RetryQueue?
    private var mainWindow: MainWindowController?
    private var onboardingWindow: OnboardingWindowController?
    private var cancellables: Set<AnyCancellable> = []

    private var previousState: DictationState = .idle
    private var sessionStartedAt: Date?
    private var elapsedTimer: Timer?
    private var slowTimer: Timer?
    private var dismissTask: Task<Void, Never>?

    /// The derived menu-bar picture (icon + status line + setup/stop items).
    /// Everything this controller shows in the menu bar goes through here.
    var onMenuBarStatus: ((MenuBarStatus) -> Void)?

    /// Builds a live session, or nil — which is the normal answer, since live is
    /// experimental and off by default.
    ///
    /// It lives here rather than in JotCore because it is the one place that
    /// needs both the Keychain and the Dictionary, and the coordinator should
    /// know about neither.
    /// Hints from the window being dictated into, only with "Use words on
    /// screen" on. Reading, scrubbing and ranking run off the main actor; only
    /// small chunks of lexicon lookups hop onto the main actor so NSSpellChecker
    /// never stalls recording frames or pill animations.
    nonisolated private static func screenTerms(_ context: DictationContext) async -> [String] {
        guard SettingsStore().useScreenContext, let pid = context.targetPID,
              let text = await ScreenTextReader().read(pid: pid) else { return [] }
        let known = Set(DictionaryStore().vocabulary().map { $0.lowercased() })
        let candidates = ScreenVocabulary.rankedCandidates(in: text, excluding: known)
        guard !candidates.isEmpty else { return [] }

        let chunkSize = 16
        var terms: [String] = []
        var index = 0
        while index < candidates.count, terms.count < ScreenVocabulary.maxTerms, !Task.isCancelled {
            let end = min(index + chunkSize, candidates.count)
            let batch = Array(candidates[index..<end])
            let remaining = ScreenVocabulary.maxTerms - terms.count
            let accepted = await MainActor.run { () -> [String] in
                let learner = EditLearner(isOrdinaryWord: SystemLexicon.isOrdinaryWord)
                var out: [String] = []
                for candidate in batch {
                    guard out.count < remaining else { break }
                    if !learner.isOrdinary(candidate) { out.append(candidate) }
                }
                return out
            }
            terms.append(contentsOf: accepted)
            index = end
            if index < candidates.count, terms.count < ScreenVocabulary.maxTerms {
                await Task.yield()
            }
        }
        Log.learning.info("screen hints: \(terms.count) from \(context.targetAppBundleID ?? "unknown app", privacy: .public)")
        return terms
    }

    @MainActor
    private static func makeLiveSession(
        screenTerms: @escaping @Sendable () async -> [String]
    ) -> LiveTranscribing? {
        let settings = SettingsStore()
        guard settings.liveTranscriptionActive else { return nil }
        // A live path that is reliably broken is worse than one that is off: every
        // attempt costs a handshake and then the full upload anyway, so the user
        // pays latency on every dictation for a feature that never delivers. Pause
        // after a run of failures. It is a pause, not a latch: once the cooldown
        // passes the next dictation probes, a success clears the streak and a
        // failure pauses again — so a bad hotel wifi heals itself without anyone
        // touching a setting.
        let provider = settings.transcriptionProvider
        let stats = LiveStats(provider: provider)
        if let until = stats.pausedUntil {
            Log.transcription.info(
                "live paused for \(provider.rawValue, privacy: .public) after \(stats.consecutiveFailures) consecutive failures until \(until, privacy: .public) — falling back to batch"
            )
            return nil
        }
        let dictionary = DictionaryStore()
        if provider == .parakeet {
            // Local streaming: no socket, no key, nothing leaves the Mac. It
            // still goes through the same breaker and the same
            // whole-clip-is-oracle reconciliation as the remote ones.
            return ParakeetLiveTranscriber(
                variant: settings.parakeetVariant,
                biasTerms: dictionary.sanitizedVocabulary(),
                replacementRules: { DictionaryStore().replacementRules() },
                stats: stats
            )
        }
        let useScreen = settings.useScreenContext
        let vocabulary: @Sendable () async -> [String] = {
            let extra = useScreen ? await screenTerms() : []
            return DictionaryStore().sanitizedVocabulary(adding: extra)
        }
        if provider != .gemini {
            // Each service's own streaming API (Microsoft, Grok); same rules —
            // key presence from memory, the key itself read at connect.
            guard let live = ProviderServices.liveSession(for: provider, vocabulary: vocabulary) else {
                return nil
            }
            return LiveTranscriber(
                session: live.session, modelID: live.modelID,
                replacementRules: { DictionaryStore().replacementRules() },
                stats: stats
            )
        }
        // Presence from memory; the key itself is read by the transport when it
        // connects, off the main actor. This runs between the key press and
        // engine.start(), so a Keychain query here is latency before the mic.
        guard KeychainStore.hasAPIKey else { return nil }
        let smart = settings.smartTranscriptionEnabled
        let session: LiveTranscriptionSession
        if useScreen {
            session = LiveTranscriptionSession(build: {
                let vocab = await vocabulary()
                let transport = WebSocketTransport(apiKey: { KeychainStore.loadAPIKey() ?? "" })
                let setup = LiveSetup(smart: smart, customVocabulary: vocab)
                return (transport, GeminiLiveDialect(setup: setup))
            })
        } else {
            session = LiveTranscriptionSession(
                transport: WebSocketTransport(apiKey: { KeychainStore.loadAPIKey() ?? "" }),
                setup: LiveSetup(
                    smart: smart,
                    // The same terms the batch path biases with, so switching modes
                    // does not quietly change how someone's name gets spelled — and
                    // through the same sanitizer, so a CSV-imported entry cannot
                    // carry a newline or an unbounded size onto this wire either.
                    customVocabulary: dictionary.sanitizedVocabulary()
                )
            )
        }
        return LiveTranscriber(
            session: session,
            modelID: "gemini-3.5-transcribe-live",
            replacementRules: { DictionaryStore().replacementRules() },
            stats: stats
        )
    }

    init() {
        KeychainStore.migrateDevKeyFileIfPresent()
        let client = GeminiClient(apiKey: { KeychainStore.loadAPIKey() })
        let gemini = GeminiTranscriptionService(client: client)
        // Every other service is opt-in (Settings → Advanced); the router reads
        // the choice per dictation, so a queued recording retries on the
        // current one.
        // The speech detector wraps the router, not one engine: a hold with no
        // speech in it must not become a Gemini request either, and every
        // model invents text for silence. One detector, every service.
        // One Silero speech detector shared by batch and live paths so silent
        // holds over background noise never hallucinate text in either mode.
        let speechDetector = SileroSpeechDetector()
        let service = SpeechGatedTranscriptionService(
            wrapping: RoutingTranscriptionService(
                gemini: gemini, others: ProviderServices.transcriptionServices(gemini: gemini)
            ),
            detector: speechDetector
        )
        transcriptionService = service
        // Does nothing unless the user turned on giving the model back when
        // idle; one sweeper for the process.
        ParakeetModel.startIdleSweeper()
        historyStore = try? HistoryStore.standard()
        coordinator = DictationCoordinator(
            audioFactory: { [warmEngines] in warmEngines.take() },
            transcription: service,
            insertion: InsertionCoordinator(),
            contextProvider: {
                let app = NSWorkspace.shared.frontmostApplication
                // Wake Electron/Chromium a11y NOW, while the user is still
                // speaking — doing it after the transcript exists put a
                // cross-process stall between their words and seeing them.
                AccessibilityWaker.wakeIfNeeded(
                    bundleID: app?.bundleIdentifier, pid: app?.processIdentifier
                )
                return DictationContext(
                    targetAppBundleID: app?.bundleIdentifier,
                    targetAppName: app?.localizedName,
                    targetPID: app?.processIdentifier
                )
            },
            makeLiveSessionWithScreenTerms: Self.makeLiveSession,
            screenTerms: { await Self.screenTerms($0) },
            shouldDiscardAsNoSpeech: { cafURL in
                guard SettingsStore().speechGate else { return false }
                return await speechDetector.containsSpeech(cafURL: cafURL) == false
            },
            postProcessLive: { result, context in
                await TonePass.applyToLive(result, context: context, gemini: gemini)
            }
        )
    }

    private var needsOnboarding: Bool {
        // A deliberate "I'll add it later" is remembered — the wizard must not
        // re-trap that user every launch; the menu bar carries the key nudge.
        // The same goes for "Skip for now" on the mic: after a finished setup, a
        // missing mic is an attention icon and a menu item that opens the
        // privacy pane, not the whole wizard at every launch.
        OnboardingPolicy.presentsAtLaunch(
            completed: SettingsStore().hasCompletedOnboarding,
            hasTranscriptionKey: SettingsStore().hasTranscriptionKey,
            microphoneAuthorized: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            accessibilityTrusted: AXIsProcessTrusted()
        )
    }

    func start() {
        applyHotkeySettings()
        // Intents flow through one AsyncStream consumed sequentially — independent
        // Task hops have no ordering guarantee under load (audit L35).
        let (intentStream, continuation) = AsyncStream.makeStream(of: (HotkeyIntent, Int).self)
        engine.onIntent = { intent, press in
            continuation.yield((intent, press))
        }
        Task { @MainActor [weak self] in
            for await (intent, press) in intentStream {
                guard let self else { break }
                // The newest press heard of: what a session-ended notice names.
                self.latestPress = max(self.latestPress, press)
                let accepted = self.coordinator.handle(intent)
                if !accepted, intent == .begin {
                    // A refused begin is a dictation that did not happen, so it
                    // gets the same error earcon any other failure would: the
                    // coordinator's hint explains it, but the user is usually
                    // looking at the app they are dictating into, not the pill.
                    self.earcons.play(.error)
                }
                if !accepted, intent == .begin,
                   HotkeySessionSync.shouldResetGrammar(
                       afterRefusedBeginIn: self.coordinator.state,
                       handsFreePending: self.coordinator.isHandsFreePending
                   ) {
                    // Refused begin (secure field / busy): the grammar armed a
                    // phantom session — snap it back or a Space-lock on it
                    // strands .locked and eats the next dictation. (Not during
                    // UI-started hands-free: there the press is the stop.)
                    self.engine.resetGrammar(press: press)
                }
            }
        }

        NotificationCenter.default.addObserver(forName: .pillStopTapped, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.coordinator.handle(.finalize)
            }
        }
        NotificationCenter.default.addObserver(forName: .pillDotTapped, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.startHandsFree()
            }
        }
        NotificationCenter.default.addObserver(forName: .pillUndoLearnedTapped, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.undoLearned()
            }
        }
        learning.onLearned = { [weak self] learned in
            self?.showLearned(learned)
        }
        // Settings must take effect the moment they're flipped — not on the next
        // unrelated pill transition (dogfood: resting-dot toggle "didn't work").
        NotificationCenter.default.addObserver(forName: .gtSettingDidChange, object: nil, queue: .main) { [weak self] note in
            // Read the key out here: `Notification` is not Sendable, so only the
            // String may cross into the main-actor task.
            let key = note.object as? String
            Task { @MainActor in
                self?.applySettingChange(key: key)
            }
        }
        // Parakeet's first load on a Mac can take minutes (a one-time Neural
        // Engine compile). A dictation waiting on it must say so, not sit on
        // the processing pill looking broken; it finishes once the model is in.
        NotificationCenter.default.addObserver(forName: .parakeetReadinessDidChange, object: nil, queue: .main) { [weak self] note in
            guard note.object as? ParakeetModel.Readiness == .preparing else { return }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self, await ParakeetModel.isPreparing() else { return }
                if case .transcribing = self.coordinator.state {
                    self.showNotice("Getting Parakeet ready — first use only, this can take a minute or two", for: 10.0, sound: nil)
                }
            }
        }
        // Auto-degrade must never be silent: the user's next dictations arrive
        // verbatim, and they deserve to know why and where to turn it back on.
        NotificationCenter.default.addObserver(forName: .gtSmartFormattingAutoDegraded, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                // Deferred: this fires MID-SESSION (inside the cleanup call) and a
                // direct notice would be stomped by the session's own transitions.
                // Don't assert what we haven't read: with Smart transcription off,
                // or on the legacy endpoint, "still on" would be a lie.
                let settings = SettingsStore()
                let stillSmart = settings.smartTranscriptionEnabled && !settings.usesLegacyTranscribeEndpoint
                let tail = stillSmart
                    ? "Smart transcription is still on."
                    : "Re-enable it in Settings → Dictation."
                self?.showBackgroundNotice("Turned off tone matching — the second model kept misfiring. \(tail)", for: 5.0, sound: nil)
            }
        }

        // A prewarmed graph is bound to the device it was built for — rebuild it
        // the moment the input moves, so the first dictation on new AirPods is
        // as fast as the last one on the old mic.
        AudioInputDevices.startMonitoringDefaultChanges()
        NotificationCenter.default.addObserver(forName: .jotDefaultInputChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                Log.audio.info("default input changed — refreshing the warm capture graph")
                self?.warmEngines.refresh()
            }
        }

        bind()
        startHistoryServices()

        // Coming back from System Settings is the moment a grant is most likely
        // to have happened — check then, rather than waiting for the next poll.
        let activations: [(NotificationCenter, Notification.Name)] = [
            (NotificationCenter.default, NSApplication.didBecomeActiveNotification),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.didActivateApplicationNotification),
        ]
        for (center, name) in activations {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.permissionPoll != nil else { return }
                    self.recheckPermissions()
                }
            }
        }

        // F15: finalize gracefully when the Mac sleeps mid-recording (audit L1).
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .recording = self.coordinator.state {
                    Log.session.info("system sleeping — finalizing active dictation")
                    self.coordinator.handle(.finalize)
                }
            }
        }

        // Retention shouldn't depend on relaunches (audit L11): purge about
        // every 6h. Deferrable maintenance, so the system picks the moment
        // (NSBackgroundActivityScheduler reference, checked 2026-10-18: "data
        // maintenance", "intervals of 10 minutes or more"); the block already
        // runs on a background-QoS serial queue.
        retentionScheduler.repeats = true
        retentionScheduler.interval = 6 * 3600
        retentionScheduler.schedule { completion in
            RetentionPolicy().purgeExpiredAudio()
            completion(.finished)
        }

        if needsOnboarding {
            presentOnboarding()
            reportSetupIncomplete() // the menu must be truthful even mid-wizard
        } else {
            activateEngine()
        }

        if FnUsageAdvisor.karabinerIsPresent() {
            Log.hotkey.warning("Karabiner-Elements detected — fn capture may conflict")
        }
    }

    /// True once engine.start() has succeeded — status-line rewrites must never
    /// paint "Ready" over an unstarted engine's attention message.
    private var engineActive = false

    private func activateEngine() {
        if engine.start() {
            engineActive = true
            if SettingsStore().hasTranscriptionKey {
                // A (possibly new) key is in place: clear a lingering auth /
                // model-access attention icon. With no key, the derived status
                // says exactly where to go.
                keyProblem = nil
                warmEngines.prewarmNext()
            }
            refreshStatus()
            hud.show()
            // Only now does a pill exist to paint into. Called here rather than in
            // start() because the onboarding path never reaches activateEngine()
            // until permissions are granted — and the migrating cohort is exactly
            // the cohort that gets re-prompted.
            announceSmartRestoredIfNeeded()
            // Idle time, not insert time: Sauce's one-time keyboard-layout
            // lookup otherwise lands between transcript-ready and ⌘V.
            Task { @MainActor in PasteInserter.warmKeyboardLayout() }
        } else {
            Log.hotkey.info("dictation key not active yet — watching for the Accessibility grant")
            refreshStatus()
        }
    }

    // MARK: - Menu-bar status and the permission watch

    /// The last `.auth` / `.modelAccess` failure — the toast lasts seconds, the
    /// broken key does not. Cleared by a dictation that lands or a new key.
    private var keyProblem: DictationFailure?
    /// Recomputed only at rest, so a session's transitions don't each pay
    /// for the permission and key checks.
    private var lastGap: SetupGap?
    private var lastMenuBarStatus: MenuBarStatus?
    private var permissionPoll: Timer?
    private let retentionScheduler = NSBackgroundActivityScheduler(
        identifier: "\(Bundle.main.bundleIdentifier ?? "com.ammaar.jot").retention"
    )

    private func currentSetupGap() -> SetupGap? {
        SetupGap.first(
            accessibilityTrusted: AXIsProcessTrusted(),
            engineActive: engineActive,
            microphoneAuthorized: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            hasAPIKey: SettingsStore().hasTranscriptionKey
        )
    }

    /// The only writer of the menu bar. Icon and line used to be assigned by
    /// whichever code ran last, so the coordinator's async `.idle` replay at
    /// launch wiped the attention icon setup had just raised.
    private func refreshStatus(for state: DictationState? = nil) {
        let state = state ?? coordinator.state
        // At rest by BOTH accounts. A key press publishes `.idle` on its way to
        // `.warming`, and state reaches us a hop late — by the time that `.idle`
        // lands the coordinator is already warming, and the mic's deferred
        // start is queued behind this. Checks there are pure key-press latency.
        if state.isAtRest, coordinator.state.isAtRest {
            lastGap = currentSetupGap()
        }
        let status = MenuBarStatus.derive(
            state: state, gap: lastGap, keyProblem: keyProblem,
            keyName: SettingsStore().hotkeyKey.displayName
        )
        if status != lastMenuBarStatus {
            lastMenuBarStatus = status
            onMenuBarStatus?(status)
        }
        watchPermissionsIfNeeded()
    }

    /// Accessibility and the mic are granted in System Settings, which tells
    /// the app nothing. Without this, a grant made after onboarding closed left
    /// the dictation key dead until relaunch. Polls only while a permission is
    /// actually missing.
    private func watchPermissionsIfNeeded() {
        let watching = lastGap?.isPermission == true
        if watching, permissionPoll == nil {
            let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in self?.recheckPermissions() }
            }
            timer.tolerance = 0.5
            RunLoop.main.add(timer, forMode: .common)
            permissionPoll = timer
        } else if !watching, let timer = permissionPoll {
            timer.invalidate()
            permissionPoll = nil
        }
    }

    private func recheckPermissions() {
        // Mid-onboarding the wizard paces activation itself (Accessibility
        // screen, mic grant, Try It) — the key should not go live under the
        // welcome screen just because a poll happened to tick.
        if !engineActive, onboardingWindow == nil, AXIsProcessTrusted() {
            Log.hotkey.info("Accessibility granted — starting the dictation key")
            activateEngine()
        } else {
            refreshStatus()
        }
    }

    /// The menu's setup item: go straight to whatever is missing.
    func fixSetup() {
        switch currentSetupGap() {
        case .accessibility:
            // Clears a record left by an earlier build before prompting: whoever
            // reaches for the menu's fix has had the app running a while, so the
            // likely cause is a rebuild whose row is still listed and switched
            // on. Plain `request()` would reopen that same list and change
            // nothing. Onboarding uses `request()` because a first run has no
            // stale row to clear.
            Task { await AccessibilityTrust.clearStaleRecordAndRequest() }
        case .microphone:
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                    Task { @MainActor in self?.refreshStatus() }
                }
            } else {
                // macOS asks once; after a denial only the privacy pane can help.
                NSWorkspace.shared.open(AccessibilityTrust.microphoneSettingsURL)
            }
        case .apiKey:
            openSettings(section: "transcription")
        case .keyInactive:
            if onboardingWindow == nil { activateEngine() }
            if !engineActive { presentOnboarding() }
        case nil:
            refreshStatus()
        }
    }

    /// - Parameter resuming: pick up at the step it was closed on. Setup the
    ///   user asked to run again starts from the top instead.
    private func presentOnboarding(resuming: Bool = true) {
        guard onboardingWindow == nil else {
            onboardingWindow?.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = OnboardingWindowController(
            resuming: resuming,
            onFinished: { [weak self] in
                guard let self else { return }
                SettingsStore().setHasCompletedOnboarding(true)
                self.onboardingWindow?.close()
            },
            onClosed: { [weak self] in
                guard let self else { return }
                self.onboardingWindow = nil
                // Unconditional: activateEngine handles every sub-state honestly
                // (no key → attention + Settings pointer; no AX → attention +
                // grant message). The old guard left the app INERT with the menu
                // stuck on "Starting up…" (production pass 2).
                self.activateEngine()
                if self.needsOnboarding {
                    self.reportSetupIncomplete()
                }
            },
            // Try-It's reveal card reads the freshest record to show what the
            // cleanup pass did to the user's own words.
            latestRecord: { [historyStore] in historyStore?.records(limit: 1).first }
        )
        onboardingWindow = window
        window.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Names the first missing prerequisite — never leaves the construction
    /// placeholder ("Starting up…") in the menu bar.
    private func reportSetupIncomplete() {
        refreshStatus() // the gap order lives in SetupGap.first
    }

    func applyHotkeySettings() {
        let settings = SettingsStore()
        engine.setKey(settings.hotkeyKey)
        engine.setDoubleTapLockEnabled(settings.doubleTapLockEnabled)
    }

    private func applySettingChange(key: String?) {
        switch key {
        case "showIdleIndicator":
            // Re-apply only when resting — setPill maps idleDot ⇄ hidden by the
            // setting; never touch an active session's pill.
            if hud.model.state == .idleDot || hud.model.state == .hidden {
                setPill(.idleDot)
            }
        case "hotkeyKey", "doubleTapLock":
            applyHotkeySettings()
            // The menu-bar status line names the key; the derivation keeps an
            // attention message ("Grant Accessibility…") over "Ready".
            refreshStatus()
        case "learnFromEdits":
            if !SettingsStore().learnFromEdits {
                learning.stop() // off means no re-read, not even the one already scheduled
            }
        case "accessibility", "microphone", "tryIt":
            // Granted mid-onboarding (or the wizard reached Try It): wake the
            // engine so the Try-It screen works. The mic case matters when
            // Accessibility was already granted — that screen's poll never
            // fires then, and nothing else would start the key.
            if !engineActive {
                activateEngine()
            } else {
                refreshStatus()
            }
        case "apiKey", "transcriptionProvider", "parakeetVariant", "ggufModel":
            // Save and delete keep `hasKey` current before they post this. A
            // service switch asks the same question of the other service's key.
            // Parakeet and GGUF load as soon as chosen (or release when another
            // service is picked), so the first dictation is not the slow one.
            ParakeetModel.prewarmIfSelected()
            TranscribeNative.prewarmIfSelected()
            if SettingsStore().hasTranscriptionKey {
                // A new key is the fix an auth / model-access icon asked for.
                // If it is no better, the next dictation raises it again.
                keyProblem = nil
                // Covers the "I'll add it later" onboarding path, where the
                // engine was never started: a key or local model arriving in
                // Settings must bring the whole app to life, not just flip a badge.
                // engine.start() is reentrant; hud.show() is idempotent.
                activateEngine()
                // Fires only on a SUCCESSFUL save. Dictations parked behind a
                // rejected key or missing model retry now — that is the promise
                // the queue made.
                Task { await retryQueue?.drain(trigger: .apiKeyChanged) }
            } else {
                // Through the one writer, never around it: painting the gap
                // directly left refreshStatus's cache believing "Ready" was
                // still on screen, so saving a key again was deduped and the
                // menu stayed on "Add your Gemini API key" for good.
                refreshStatus()
            }
        case "appleSpeechLocale", "appleSpeechInstalled":
            if keyProblem == .modelAccess {
                keyProblem = nil
            }
            if SettingsStore().hasTranscriptionKey {
                activateEngine()
            } else {
                refreshStatus()
            }
            Task { await retryQueue?.drain(trigger: .transcriptionConfigChanged) }
        case "endpointOverride", "transcribeModelOverride", "legacyTranscribeEndpoint", "microsoftResource",
             _ where key?.hasPrefix("modelOverride.") == true:
            // The only thing that can rescue rows that failed "model": the user
            // changed the model, endpoint or transport. (Advanced commits these
            // on Return/Apply, never per keystroke.)
            // That is the fix a model-access icon pointed at — same rule as a
            // new key clearing an auth one. A config that is still wrong
            // raises it again on the next dictation or drain.
            if keyProblem == .modelAccess {
                keyProblem = nil
                refreshStatus()
            }
            Task { await retryQueue?.drain(trigger: .transcriptionConfigChanged) }
        default:
            break
        }
    }

    // MARK: - History, recovery, retry queue

    private func startHistoryServices() {
        guard let historyStore else {
            Log.history.error("HistoryStore unavailable — history features disabled")
            return
        }
        coordinator.onSessionDiscard = { id in
            historyStore.delete(id: id.uuidString, removeFolder: false)
        }
        coordinator.onSessionUpdate = { meta, folder in
            historyStore.upsert(meta: meta, folder: folder)
            // "Never keep audio": purge the moment a transcript exists (audit #2).
            // Same helper the retry drain and crash recovery use.
            RetentionPolicy.purgeAudioIfNeverKeep(meta: meta, folder: folder)
        }
        coordinator.onPartialTranscript = { [weak self] in
            // Queued, never shown now: the state is already terminal but the
            // pill has yet to hear of it, and its result would paint over this.
            // That same transition flushes the queue, after the result's moment.
            self?.pendingNotice = ("Some words may be missing — the recording is in History", 5.0, nil)
        }

        let scanner = RecoveryScanner(store: historyStore, transcription: transcriptionService)
        scanner.onRecovered = { [weak self] message in
            self?.showBackgroundNotice(message, for: 4.0, sound: .success)
        }
        recoveryScanner = scanner

        let queue = RetryQueue(store: historyStore, transcription: transcriptionService)
        queue.activeSessionFolder = { [weak self] in self?.coordinator.activeSessionFolder }
        queue.onDrained = { [weak self] count in
            let message = count == 1
                ? "Your queued dictation is ready — it's in History"
                : "\(count) queued dictations are ready — they're in History"
            self?.showBackgroundNotice(message, for: 4.0, sound: .success)
        }
        queue.onTranscriptionSucceeded = { [weak self] in
            // A drained or retried row came back with words: whatever the
            // attention icon was holding against the key or model is fixed.
            guard let self, self.keyProblem != nil else { return }
            self.keyProblem = nil
            self.refreshStatus()
        }
        queue.onDrainBlocked = { [weak self] error in
            let message: String
            switch error {
            case .auth:
                message = "Queued dictations are waiting — fix your API key in Settings → Transcription"
            case .modelUnavailable:
                message = "Queued dictations can't reach the transcription model — check Settings → \(SettingsStore().transcriptionProvider == .gemini ? "Advanced" : "Transcription")"
            default:
                message = "Daily quota reached — queued dictations will retry tomorrow"
            }
            self?.showBackgroundNotice(message, for: 5.0, sound: nil)
        }
        retryQueue = queue

        // Both walk EVERY recording folder and read every meta.json. On the main
        // actor that grows without bound as history grows — and the hotkey is
        // already armed, so a key press would queue behind it.
        Task {
            await scanner.scanAndRecover()
            queue.start()
            Task.detached(priority: .utility) {
                RetentionPolicy().purgeExpiredAudio()
            }
        }
    }

    func openHistory() {
        openMainWindow(section: .history)
    }

    func openSettings(section: String? = nil) {
        // With no pane asked for, the one last looked at.
        openMainWindow(section: section.flatMap(MainSection.init(rawValue:)) ?? MainWindowModel.lastSettingsSection)
    }

    func openDictionary() {
        openMainWindow(section: .dictionary)
    }

    /// jot://onboarding — re-run setup on demand (also drives headless UI checks).
    func presentOnboardingManually() {
        presentOnboarding(resuming: false)
    }

    private func openMainWindow(section: MainSection) {
        if mainWindow == nil {
            mainWindow = MainWindowController(
                store: historyStore,
                onRetry: { [weak self] record in
                    Task { @MainActor [weak self] in
                        guard let self, let queue = self.retryQueue else { return }
                        // Every outcome is shown — a Retry that silently does
                        // nothing reads as broken.
                        switch await queue.retrySingle(record) {
                        case .recovered:
                            self.showNotice("Transcribed again — the new text is in History", for: 3.0, sound: .success)
                        case .recoveredPartly:
                            self.showNotice("Transcribed again — some words may still be missing", for: 4.0, sound: nil)
                        case .queuedForNetwork:
                            self.showNotice("Still offline — will retry automatically when you're back", for: 4.0, sound: nil)
                        case .offline:
                            self.showNotice("You're offline — try again when you're back. Your text is unchanged", for: 4.0, sound: nil)
                        case .busy:
                            self.showNotice("Already retrying your queued dictations…", for: 2.5, sound: nil)
                        case .inFlight:
                            self.showNotice("Still finishing this one — try again in a moment", for: 2.5, sound: nil)
                        case .failed:
                            self.showNotice("Retry didn't work — the row has the details", for: 3.0, sound: nil)
                        case .failedKeptText:
                            self.showNotice("Retry didn't work — your original text is unchanged", for: 3.0, sound: nil)
                        case .keptCorrection:
                            self.showNotice("Kept your fix — the retry finished after you edited it", for: 3.0, sound: nil)
                        case .audioGone(let hasText):
                            self.showNotice(hasText
                                ? "The audio for this one is gone — only the text remains"
                                : "The audio for this one is gone — there's nothing left to transcribe",
                                for: 4.0, sound: nil)
                        case .blocked, .deleted:
                            break // blocked → onDrainBlocked notice; deleted → the user's own action
                        }
                    }
                },
                onCorrect: { [weak self] record, original, text in
                    guard let self else { return }
                    guard self.historyStore?.updateTranscript(of: record, to: text) == true else {
                        self.showNotice("Couldn't save that fix — the original text is unchanged", for: 3.0, sound: nil)
                        return
                    }
                    if let learned = self.learning.learnFromFix(original: original, corrected: text) {
                        self.showLearned(learned)
                    }
                },
                onDeleteAllHistory: { [weak self] in
                    guard let self else { return }
                    if let store = self.historyStore {
                        store.deleteAll(
                            removeFolders: true,
                            sparing: self.coordinator.activeSessionFolder
                        )
                    } else {
                        // No DB handle (quarantined at launch) must not turn the
                        // destructive button into a silent no-op — the folders
                        // are the actual data; sweep them directly.
                        let folders = (try? FileManager.default.contentsOfDirectory(
                            at: FileLayout.recordingsRoot, includingPropertiesForKeys: nil
                        )) ?? []
                        let active = self.coordinator.activeSessionFolder?.standardizedFileURL
                        for folder in folders where folder.hasDirectoryPath && folder.standardizedFileURL != active {
                            try? FileManager.default.removeItem(at: folder)
                        }
                    }
                    // Wiping history also forgets the paste-last buffer.
                    self.coordinator.clearLastResult()
                    // …and what auto-learn was holding about those dictations:
                    // the insertion it is still watching (it would re-read the
                    // user's field for words they just deleted) and the
                    // sightings and undo list built from them.
                    self.learning.stop()
                    LearningStore().reset()
                }
            )
        }
        mainWindow?.show(section: section)
    }

    /// UI-initiated hands-free session (idle-dot click, menu item). Note: the
    /// hotkey engine's grammar stays idle for these, so ending the session is via
    /// the pill's stop button or a press-and-release of the dictation key.
    func startHandsFree() {
        // No session without a visible pill and a working stop path: before the
        // engine is active there is no pill surface and no fn stop gesture — a
        // hot mic with zero UI (production pass 2).
        guard engineActive else {
            if needsOnboarding {
                presentOnboarding()
            } else {
                NSSound.beep()
            }
            return
        }
        // Only lock in a session that actually started. `.begin` is refused
        // while the previous dictation is still finishing (and on a secure
        // field), and locking in anyway latched hands-free onto a session that
        // did not exist — the next press then read as the stop for it.
        guard coordinator.handle(.begin) else {
            earcons.play(.error)
            return
        }
        coordinator.handle(.lockIn)
    }

    /// Stops the dictation being recorded, or starts a hands-free one. While
    /// the last one is still transcribing this is the refused start, error
    /// earcon included: nothing is recording, so there is nothing to stop.
    func toggleHandsFree() {
        switch coordinator.state {
        case .warming, .recording: coordinator.handle(.finalize)
        default: startHandsFree()
        }
    }

    /// Cmd-Q mid-recording must not strand the words — the coordinator closes
    /// the CAF and writes .recorded meta; next launch's RecoveryScanner picks
    /// the transcript up. False when there is nothing to wait for.
    var needsTerminationGrace: Bool { coordinator.needsTerminationGrace }

    func prepareForTermination() async {
        await coordinator.prepareForTermination()
    }

    func pasteLastTranscript() {
        guard let text = coordinator.lastResult else {
            // A silent no-op reads as a broken menu item.
            showNotice("Nothing to paste yet — dictate something first", for: 2.5, sound: nil)
            return
        }
        Task { @MainActor [weak self] in
            let app = NSWorkspace.shared.frontmostApplication
            let context = DictationContext(
                targetAppBundleID: app?.bundleIdentifier,
                targetAppName: app?.localizedName,
                targetPID: app?.processIdentifier
            )
            // Never auto-submit on manual "Paste Last Transcript": the user
            // asked to paste text, not press Return in whatever app is frontmost.
            switch await InsertionCoordinator().insert(text, context: context, allowSubmit: false) {
            case .inserted:
                break
            case .fellBackToClipboard, .frontmostChanged:
                self?.showNotice("Copied — press ⌘V to paste", for: 3.0, sound: nil)
            case .blockedSecureField:
                self?.showNotice("Secure input is on — can't paste here", for: 3.0, sound: nil)
            }
        }
    }

    // MARK: - State → HUD/earcons (frame-synced: sound fires on the same tick)

    /// Matches GeminiSweep's duration — the finished sentence stays up exactly
    /// as long as the sweep across it takes.
    private static let correctionHold: TimeInterval = 1.5
    private var correctionHoldUntil = Date.distantPast
    private var correctionDeferral: DispatchWorkItem?

    private func bind() {
        coordinator.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                self?.transition(to: state)
            }
            .store(in: &cancellables)

        coordinator.$micLevel
            .receive(on: DispatchQueue.main)
            .sink { [weak self] level in
                self?.hud.model.level = level
            }
            .store(in: &cancellables)

        coordinator.$coachingHint
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] hint in
                self?.showNotice(hint, for: 3.0, sound: nil)
            }
            .store(in: &cancellables)

        // Deliberately NOT routed through coachingHint: that sink calls
        // showNotice(for: 3.0), which would arm a fresh three-second dismiss
        // timer on every token and leave the pill flickering between states for
        // the whole dictation.
        coordinator.$partialTranscript
            .receive(on: DispatchQueue.main)
            .sink { [weak self] text in
                guard let self else { return }
                // The session ends immediately after the correction lands, which
                // clears this — and clearing it mid-sweep means the animation the
                // whole treatment exists for is never actually seen. How long the
                // finished sentence stays on screen is a display decision, so the
                // display layer makes it: ignore the clear until the sweep is done.
                if text.isEmpty, Date() < self.correctionHoldUntil { return }
                self.hud.model.partial = text
            }
            .store(in: &cancellables)

        coordinator.$correctedTranscript
            .receive(on: DispatchQueue.main)
            .sink { [weak self] text in
                guard let self, !text.isEmpty else { return }
                self.hud.model.corrected = text
                self.hud.model.correction = self.coordinator.correctionSegments
                // An edit needs longer on screen than a plain swap: the marked
                // words have to be readable before they collapse.
                let hold = self.coordinator.correctionSegments.isEmpty
                    ? Self.correctionHold
                    : CorrectionView.total + 0.35
                self.correctionHoldUntil = Date().addingTimeInterval(hold)
                // Clear it ourselves once the sweep has run, so the pill does not
                // carry the last dictation's words into the next one.
                DispatchQueue.main.asyncAfter(deadline: .now() + hold) { [weak self] in
                    guard let self, self.coordinator.partialTranscript.isEmpty else { return }
                    self.hud.model.partial = ""
                    self.hud.model.corrected = ""
                    self.hud.model.correction = []
                }
            }
            .store(in: &cancellables)
    }

    private func transition(to state: DictationState) {
        defer { previousState = state }
        dismissTask?.cancel()

        // Esc must reach us even when the grammar is idle: in-flight transcription
        // and UI-started hands-free are "externally active" (audit L8/L13).
        // NOT .inserting: cancel is rejected there by design (the text exists),
        // so consuming Esc would just eat the user's keystroke for ~1s.
        // .warming too: a UI-started hands-free session sits there until the
        // engine is up, with no grammar session to own Esc. The router only
        // falls back to this when the grammar is idle, so a held-key session's
        // warming Esc still goes through the grammar exactly as before.
        switch state {
        case .warming, .finalizing, .transcribing, .recording:
            engine.setExternalSessionActive(true)
        default:
            engine.setExternalSessionActive(false)
        }
        // Capture ended without the grammar's say-so (pill stop, cap, engine
        // death, disk, sleep): a grammar still .locked would eat every Esc and
        // turn the next press into a stop that records nothing.
        if HotkeySessionSync.shouldEndGrammarSession(from: previousState, to: state, live: coordinator.state) {
            engine.sessionEnded(press: latestPress)
        }

        // Background notices deferred during a live session flush once it ends.
        if case .idle = state { flushPendingNotice() }
        if state.isTerminal { flushPendingNotice() }
        if state.isTerminal { scheduleLearnedToast() }

        // Key/permission problems persist beyond the toast — the menu bar icon
        // carries the attention state until resolved (audit L12).
        switch state {
        case .failed(let failure) where failure == .auth || failure == .modelAccess:
            keyProblem = failure
        case .done(.inserted), .done(.copiedToClipboard), .done(.awaitingChip), .done(.heldForSecureField):
            keyProblem = nil // the key demonstrably works
        default:
            break
        }
        refreshStatus(for: state)

        switch state {
        case .idle:
            setPill(.idleDot)

        case .warming:
            // Before this dictation changes the field: if it goes where the last
            // one went, re-read that spot now (§4.3 "and at next dictation").
            learning.dictationWillBegin()
            correctionDeferral?.cancel()
            correctionDeferral = nil
            correctionHoldUntil = .distantPast
            sessionStartedAt = Date()
            // A loaded local model is not necessarily a warm one — Core ML
            // gives its buffers back under memory pressure, and the run that
            // reclaims them pays for it. Refresh it now, while the user is
            // still speaking, instead of inside their transcription. It
            // returns at once for a model that ran in the last minute, and
            // does nothing at all for a cloud service.
            ParakeetModel.prewarmIfSelected()
            TranscribeNative.prewarmIfSelected()
            earcons.play(.start)
            hud.repositionToActiveScreen() // follow the dictation display (audit L14)
            setPill(.listening(locked: false))
            startElapsedTimer()

        case .recording(let locked):
            if case .recording(false) = previousState, locked {
                earcons.play(.lock)
            }
            setPill(.listening(locked: locked))

        case .finalizing:
            earcons.play(.stop)
            stopElapsedTimer()
            setPill(.processing)
            armSlowTimer()

        case .transcribing, .inserting:
            setPill(.processing)

        case .done(let outcome):
            clearSlowTimer()
            if outcome == .inserted, let text = coordinator.lastResult {
                // The insertion ladder verified the frontmost app is the target.
                let app = NSWorkspace.shared.frontmostApplication
                learning.didInsert(text, targetPID: app?.processIdentifier, bundleID: app?.bundleIdentifier)
            }
            // The text has ALREADY landed at the cursor by now — insertion is not
            // waiting on anything here. What waits is the pill: a correction that
            // just fired needs its sweep to finish, and jumping straight to the
            // success badge cuts it off mid-travel, which is exactly the "it just
            // switched back and showed the new text" complaint. Only the visual
            // is deferred, never the words.
            let remaining = correctionHoldUntil.timeIntervalSinceNow
            if remaining > 0 {
                let work = DispatchWorkItem { [weak self] in self?.handleOutcome(outcome) }
                correctionDeferral?.cancel()
                correctionDeferral = work
                DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
            } else {
                handleOutcome(outcome)
            }

        case .cancelled:
            clearSlowTimer()
            stopElapsedTimer()
            // Short accidental taps stay silent; deliberate cancels get the soft damp.
            if let startedAt = sessionStartedAt, Date().timeIntervalSince(startedAt) > 0.5 {
                earcons.play(.cancel)
            }
            setPill(.idleDot)

        case .failed(let failure):
            clearSlowTimer()
            stopElapsedTimer()
            earcons.play(.error)
            showError(Self.copy(for: failure))
        }
    }

    private func handleOutcome(_ outcome: DictationOutcome) {
        switch outcome {
        case .inserted:
            earcons.play(.success)
            let words = coordinator.lastResult.map { $0.split(separator: " ").count }
            setPill(.success(words: words))
            dismissAfter(0.7)
        case .copiedToClipboard:
            earcons.play(.success)
            showNotice("Copied — press ⌘V to paste", for: 4.0, sound: nil)
        case .awaitingChip:
            showNotice("You switched apps — press ⌘V to paste", for: 5.0, sound: nil)
        case .heldForSecureField:
            showNotice("Secure input is on — saved to History", for: 4.0, sound: nil)
        case .queuedForRetry:
            showNotice("You're offline — saved to History", for: 4.0, sound: nil)
        case .silent:
            consecutiveSilentSessions += 1
            if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
                showNotice("Microphone access is off — re-enable it in System Settings → Privacy & Security", for: 5.0, sound: nil)
                refreshStatus() // attention icon + the menu's "Open Microphone Settings…"
            } else if coordinator.lastSilenceReason == .tooNoisy {
                // A loud room with nothing above it. The recording is kept, so say
                // where it went — this is the one no-speech case with a Retry.
                showNotice("Too noisy to make out speech — saved to History", for: 4.0, sound: nil)
            } else if consecutiveSilentSessions >= 2 {
                // Twice in a row is a muted/zero-volume mic, not a quiet user.
                showNotice("Didn't catch any speech — check your mic's input volume in System Settings", for: 5.0, sound: nil)
            } else {
                showNotice("Didn't catch any speech", for: 2.0, sound: nil)
            }
        }
        if case .silent = outcome {} else {
            consecutiveSilentSessions = 0
        }
    }

    /// Consecutive no-speech outcomes — two in a row means the MIC is the
    /// problem, and the user deserves better advice than a shrug.
    private var consecutiveSilentSessions = 0

    // MARK: - Pill helpers

    private func setPill(_ state: PillState) {
        // "Only while dictating" preference: the resting dot becomes nothing.
        if case .idleDot = state, !SettingsStore().showIdleIndicator {
            hud.model.state = .hidden
        } else {
            hud.model.state = state
        }
        if case .processing = state {} else {
            hud.model.slow = false
        }
    }

    /// Notices about BACKGROUND events (retry drain, recovery, auto-degrade)
    /// must never hijack a live session's pill — they wait for it to end.
    /// Session-critical notices (cap warning, device change) still interrupt.
    private var pendingNotice: (message: String, seconds: TimeInterval, sound: EarconPlayer.Earcon?)?

    /// The migration flips formatting back on for users the OLD auto-degrade had
    /// switched off — they were degraded because the cleanup model was unreliable,
    /// and native smart transcription is a different mechanism entirely. Telling
    /// them is not optional: this codebase's rule is that auto-degrade must never
    /// be silent, and silently UN-degrading is the same rule broken in the other
    /// direction. Deferred, because it fires during launch.
    private func announceSmartRestoredIfNeeded() {
        let key = "shouldAnnounceSmartRestored"
        guard UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.removeObject(forKey: key)
        // showBackgroundNotice, not showNotice: bind() replays the coordinator's
        // current .idle state a moment after launch, which repaints the pill and
        // would stomp a directly-shown notice.
        showBackgroundNotice(
            "Smart transcription is back on — the model does the formatting itself now.",
            for: 5.0, sound: nil
        )
    }

    private func showBackgroundNotice(_ message: String, for seconds: TimeInterval, sound: EarconPlayer.Earcon?) {
        switch coordinator.state {
        case .idle, .done, .cancelled, .failed:
            // A visible "Learned" toast carries the only Undo for that word —
            // a background notice waits its turn rather than take it away.
            if let remaining = learnedToastRemaining {
                pendingNotice = (message, seconds, sound)
                flushPendingNotice(after: remaining)
            } else {
                showNotice(message, for: seconds, sound: sound)
            }
        default:
            pendingNotice = (message, seconds, sound)
        }
    }

    /// The default delay gives the terminal pill (success check / error chip)
    /// its moment first.
    private func flushPendingNotice(after delay: TimeInterval = 1.8) {
        guard let notice = pendingNotice else { return }
        pendingNotice = nil
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self else { return }
            switch self.coordinator.state {
            case .idle, .done, .cancelled, .failed:
                if let remaining = self.learnedToastRemaining {
                    // The learned toast went up meanwhile: after it, not over it.
                    self.pendingNotice = self.pendingNotice ?? notice
                    self.flushPendingNotice(after: remaining)
                } else {
                    self.showNotice(notice.message, for: notice.seconds, sound: notice.sound)
                }
            default:
                // A new session started — re-queue for its end.
                self.pendingNotice = self.pendingNotice ?? notice
            }
        }
    }

    private func showNotice(_ message: String, for seconds: TimeInterval, sound: EarconPlayer.Earcon?) {
        if let sound {
            earcons.play(sound)
        }
        setPill(.notice(message))
        dismissAfter(seconds)
    }

    private func showError(_ message: String) {
        setPill(.error(message))
        dismissAfter(6.0)
    }

    private func dismissAfter(_ seconds: TimeInterval) {
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            // Re-derive from coordinator state — a hardcoded .idleDot after the
            // 9-min cap warning stranded a HOT MIC behind the resting dot
            // (production pass 2, P0). Terminal/idle states still land on the dot.
            self.setPill(Self.restingPill(for: self.coordinator.state))
        }
    }

    private static func restingPill(for state: DictationState) -> PillState {
        switch state {
        case .warming: return .listening(locked: false)
        case .recording(let locked): return .listening(locked: locked)
        case .finalizing, .transcribing, .inserting: return .processing
        default: return .idleDot
        }
    }

    // MARK: - Learned words

    /// Learned while a session ran (the next-dictation check) or while the pill
    /// was busy — shown once it is quiet, like a background notice.
    private var pendingLearned: EditLearningCoordinator.Learned?
    /// What Undo on the visible toast would remove.
    private var shownLearned: EditLearningCoordinator.Learned?
    private var learnedToastTask: Task<Void, Never>?
    /// When the visible toast (and its Undo) is due to go.
    private var learnedToastUntil = Date.distantPast

    /// Time left on a "Learned" toast that is on screen right now, or nil.
    private var learnedToastRemaining: TimeInterval? {
        guard case .learned = hud.model.state else { return nil }
        let remaining = learnedToastUntil.timeIntervalSinceNow
        return remaining > 0 ? remaining : nil
    }

    private func showLearned(_ learned: EditLearningCoordinator.Learned) {
        pendingLearned = pendingLearned.map { $0.merging(learned) } ?? learned
        scheduleLearnedToast(after: 0)
    }

    /// Never over a live session, and never over another message: a success
    /// check, an error or a notice gets its full time first. A toast that never
    /// finds a quiet moment is dropped — the word is still in Dictionary with
    /// its sparkle, so nothing is lost but the announcement.
    private func scheduleLearnedToast(after delay: TimeInterval = 1.8) {
        guard pendingLearned != nil, learnedToastTask == nil else { return }
        learnedToastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            for _ in 0..<10 {
                guard let self, !Task.isCancelled else { return }
                let quietSession: Bool
                switch self.coordinator.state {
                case .idle, .done, .cancelled, .failed: quietSession = true
                default: quietSession = false
                }
                if !quietSession {
                    // A new dictation started — its end re-schedules this.
                    self.learnedToastTask = nil
                    return
                }
                if self.hud.model.state == .idleDot || self.hud.model.state == .hidden,
                   let learned = self.pendingLearned {
                    self.pendingLearned = nil
                    self.shownLearned = learned
                    self.learnedToastTask = nil
                    self.setPill(.learned(term: learned.headline, more: learned.entries.count - 1))
                    self.learnedToastUntil = Date().addingTimeInterval(JotMotion.Dwell.learnedToast)
                    self.dismissAfter(JotMotion.Dwell.learnedToast)
                    return
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            self?.pendingLearned = nil
            self?.learnedToastTask = nil
        }
    }

    private func undoLearned() {
        guard let learned = shownLearned else { return }
        shownLearned = nil
        learning.undo(learned)
        showNotice(Self.undoLearnedNotice(for: learned), for: JotMotion.Dwell.undoConfirmation, sound: nil)
    }

    private static func undoLearnedNotice(for learned: EditLearningCoordinator.Learned) -> String {
        guard learned.entries.count == 1, let entry = learned.entries.first else {
            let anyUpdatedInPlace = learned.entries.contains {
                learned.casingTurnedOn.contains($0.id) || learned.misspellingAdded.contains($0.id)
            }
            return anyUpdatedInPlace
                ? "Undid \(learned.entries.count) learned dictionary updates"
                : "Removed \(learned.entries.count) words from your dictionary"
        }
        let turnedOnCasing = learned.casingTurnedOn.contains(entry.id)
        let addedMisspelling = learned.misspellingAdded.contains(entry.id)
        switch (turnedOnCasing, addedMisspelling) {
        case (true, true):
            return "Reverted learned changes to \u{2018}\(entry.term)\u{2019}"
        case (true, false):
            return "Turned off casing for \u{2018}\(entry.term)\u{2019}"
        case (false, true):
            return "Removed learned spelling rule for \u{2018}\(entry.term)\u{2019}"
        case (false, false):
            return "Removed \u{2018}\(entry.term)\u{2019} from your dictionary"
        }
    }

    // MARK: - Timers

    private func startElapsedTimer() {
        hud.model.elapsed = 0
        elapsedTimer?.invalidate()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let startedAt = self.sessionStartedAt else { return }
                self.hud.model.elapsed = Date().timeIntervalSince(startedAt)
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    private func armSlowTimer() {
        slowTimer?.invalidate()
        slowTimer = Timer.scheduledTimer(withTimeInterval: TimeoutPolicy.slowStateUI, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.hud.model.slow = true
            }
        }
    }

    private func clearSlowTimer() {
        slowTimer?.invalidate()
        slowTimer = nil
        hud.model.slow = false
    }

    // MARK: - Copy

    private static func copy(for failure: DictationFailure) -> String {
        switch failure {
        case .network: return "Couldn't reach \(SettingsStore().transcriptionProvider.displayName) — saved to History"
        case .localModel: return "\(SettingsStore().transcriptionProvider.displayName) couldn't transcribe that — saved to History"
        case .auth:
            return !SettingsStore().hasTranscriptionKey
                ? "Add your \(SettingsStore().transcriptionProvider.displayName) API key in Settings — recording saved to History"
                : "API key isn't working — saved to History"
        case .modelAccess:
            // A 403/404 for the model: its name, an endpoint override or the
            // endpoint itself. Advanced holds all three; the key may be fine.
            return "\(MenuBarStatus.modelRefusedLine). Saved to History"
        case .badRequest: return "\(SettingsStore().transcriptionProvider.displayName) rejected the request — saved to History"
        case .rateLimited: return "Rate limited — History will retry it shortly"
        case .noMicrophone: return "No microphone found — connect one to dictate"
        case .quotaExhausted: return "Out of quota or credit on your \(SettingsStore().transcriptionProvider.displayName) key — saved to History"
        case .timeout: return "Timed out — saved to History"
        case .validation: return "Couldn't transcribe — saved to History"
        case .safetyBlocked: return "The API declined this one — saved to History"
        case .noAudio: return "Mic didn't start in time — try again"
        case .audio: return "Mic didn't start — try again"
        case .storage: return "Disk problem — couldn't save the audio"
        }
    }
}
