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
    private let speechDetector = SileroSpeechDetector()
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
    private var retryQueue: RetryQueue?
    private var mainWindow: MainWindowController?
    private var onboardingWindow: OnboardingWindowController?
    private var cancellables: Set<AnyCancellable> = []

    private var previousState: DictationState = .idle
    private var sessionStartedAt: Date?
    /// Bluetooth: the key is down but the headset's mic is not open yet.
    private var waitingForMicrophone = false
    private var elapsedTask: Task<Void, Never>?
    private var slowTask: Task<Void, Never>?
    private var dismissTask: Task<Void, Never>?

    /// The derived menu-bar picture (icon + status line + setup/stop items).
    /// Everything this controller shows in the menu bar goes through here.
    var onMenuBarStatus: ((MenuBarStatus) -> Void)?

    private static func frontmostContext(wakeAccessibility: Bool = false) -> DictationContext {
        let app = NSWorkspace.shared.frontmostApplication
        if wakeAccessibility {
            // Wake Electron/Chromium a11y at key-down, while the user is still
            // speaking, instead of stalling after the transcript arrives.
            AccessibilityWaker.wakeIfNeeded(bundleID: app?.bundleIdentifier, pid: app?.processIdentifier)
        }
        return DictationContext(
            targetAppBundleID: app?.bundleIdentifier,
            targetAppName: app?.localizedName,
            targetPID: app?.processIdentifier
        )
    }

    init() {
        let client = GeminiClient(apiKey: { KeychainStore.loadAPIKey() })
        let gemini = GeminiTranscriptionService(client: client)
        // One Silero speech detector shared by batch and live paths so silent
        // holds over background noise never hallucinate text in either mode.
        let speechDetector = speechDetector
        let service = SpeechGatedTranscriptionService(
            wrapping: RoutingTranscriptionService(
                gemini: gemini, others: ProviderServices.transcriptionServices(gemini: gemini)
            ),
            detector: speechDetector
        )
        transcriptionService = service
        ParakeetModel.startIdleSweeper()
        historyStore = try? HistoryStore.standard()
        coordinator = DictationCoordinator(
            audioFactory: { [warmEngines] in warmEngines.take() },
            transcription: service,
            insertion: InsertionCoordinator(),
            contextProvider: { Self.frontmostContext(wakeAccessibility: true) },
            makeLiveSession: ProviderServices.makeLiveTranscriber,
            screenTerms: ScreenVocabulary.collectTerms,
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
        let settings = SettingsStore()
        return OnboardingPolicy.presentsAtLaunch(
            completed: settings.hasCompletedOnboarding,
            savedStep: OnboardingPolicy.savedStep(),
            hasTranscriptionKey: settings.hasTranscriptionKey,
            microphoneAuthorized: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            accessibilityTrusted: AccessibilityTrust.isTrusted
        )
    }

    func start() {
        applyHotkeySettings()
        if SettingsStore().speechGate { Task { [speechDetector] in await speechDetector.prepare() } }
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

        hud.model.onStop = { [weak self] in self?.coordinator.handle(.finalize) }
        hud.model.onDotTap = { [weak self] in self?.startHandsFree() }
        hud.model.onUndoLearned = { [weak self] in self?.undoLearned() }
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
                // "still on" would be a lie.
                let tail = SettingsStore().smartTranscriptionEnabled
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
            refreshStatus() // menu must be truthful even mid-wizard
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
            accessibility: AccessibilityTrust.grant,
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
        // At rest by BOTH accounts: key-down publishes `.warming` while the
        // previous `.idle` replay may still be arriving, so skip checks unless
        // the live coordinator is also at rest.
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
        // Any grant, not only one for every app: a 27.3 "Choose Apps" grant
        // still runs the key, and the menu says what is missing.
        if !engineActive, onboardingWindow == nil, AccessibilityTrust.grant != .none {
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
            Task { await AccessibilityTrust.clearStaleRecordAndRequest() }
        case .accessibilitySomeApps:
            // Not a reset: that would throw away the apps the user chose.
            AccessibilityTrust.openSettings()
        case .microphone:
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                    Task { @MainActor in self?.refreshStatus() }
                }
            } else {
                // macOS asks once; after a denial only the privacy pane can help.
                AccessibilityTrust.openMicrophoneSettings()
            }
        case .apiKey:
            openSettings(section: "transcription")
        case .keyInactive:
            if onboardingWindow == nil { activateEngine() }
            guard !engineActive else { break }
            // Trusted, yet the tap cannot start: the event-posting service it
            // needs is missing, and setup has no screen that could fix that.
            if AccessibilityTrust.canPostEvents {
                presentOnboarding()
            } else {
                AccessibilityTrust.requestEventAccess()
            }
        case nil:
            refreshStatus()
        }
    }

    /// - Parameter resuming: pick up at the step it was closed on. Setup the
    ///   user asked to run again starts from the top instead.
    func presentOnboarding(resuming: Bool = true) {
        guard onboardingWindow == nil else {
            onboardingWindow?.showWindow(nil)
            NSApp.activate()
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
                self.activateEngine()
                if self.needsOnboarding {
                    self.refreshStatus()
                }
            },
            latestRecord: { [historyStore] in historyStore?.records(limit: 1).first },
            dictationKeyLive: { [weak self] in self?.engineActive ?? false }
        )
        onboardingWindow = window
        window.showWindow(nil)
        NSApp.activate()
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
        case "endpointOverride", "transcribeModelOverride", "microsoftResource",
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
        coordinator.onWordsMissing = { [weak self] why in
            // Queued, never shown now: the state is already terminal but the
            // pill has yet to hear of it, and its result would paint over this.
            // That same transition flushes the queue, after the result's moment.
            let message = switch why {
            case .modelStoppedEarly: "Some words may be missing — the recording is in History"
            case .microphoneDroppedOut: "The mic dropped out for a moment — check the text"
            }
            self?.pendingNotice = (message, 5.0, nil)
        }

        let scanner = RecoveryScanner(store: historyStore, transcription: transcriptionService)
        scanner.onRecovered = { [weak self] message in
            self?.showBackgroundNotice(message, for: 4.0, sound: .success)
        }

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
        coordinator.retryQueue = queue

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

    private func openMainWindow(section: MainSection) {
        if mainWindow == nil {
            mainWindow = MainWindowController(
                store: historyStore,
                onRetry: { [weak self] record in
                    let provider = SettingsStore().transcriptionProvider
                    Task { @MainActor [weak self] in
                        guard let self, let queue = self.retryQueue else { return }
                        if let notice = Self.retryNotice(for: await queue.retrySingle(record, provider: provider)) {
                            self.showNotice(notice.message, for: notice.seconds, sound: notice.sound)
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
                        store.deleteAll(removeFolders: true, sparing: self.coordinator.activeSessionFolder)
                    } else {
                        // No DB handle (quarantined at launch): still sweep the folders.
                        HistoryStore.sweepRecordingFolders(sparing: self.coordinator.activeSessionFolder)
                    }
                    self.coordinator.clearLastResult()
                    self.learning.stop()
                    LearningStore().reset()
                },
                onRunSetup: { [weak self] in
                    self?.presentOnboarding(resuming: false)
                }
            )
        }
        mainWindow?.show(section: section)
    }

    private static func retryNotice(for outcome: RetryQueue.RetryOutcome) -> (message: String, seconds: TimeInterval, sound: EarconPlayer.Earcon?)? {
        switch outcome {
        case .recovered: return ("Transcribed again — the new text is in History", 3.0, .success)
        case .recoveredPartly: return ("Transcribed again — some words may still be missing", 4.0, nil)
        case .waitingForOriginalService: return ("Offline — switch back to the original service or press Retry when online", 5.0, nil)
        case .queuedForNetwork: return ("Still offline — will retry automatically when you're back", 4.0, nil)
        case .offline: return ("You're offline — try again when you're back. Your text is unchanged", 4.0, nil)
        case .busy: return ("Already retrying your queued dictations…", 2.5, nil)
        case .inFlight: return ("Still finishing this one — try again in a moment", 2.5, nil)
        case .failed: return ("Retry didn't work — the row has the details", 3.0, nil)
        case .failedKeptText: return ("Retry didn't work — your original text is unchanged", 3.0, nil)
        case .keptCorrection: return ("Kept your fix — the retry finished after you edited it", 3.0, nil)
        case .audioGone(let hasText):
            return (hasText
                ? "The audio for this one is gone — only the text remains"
                : "The audio for this one is gone — there's nothing left to transcribe", 4.0, nil)
        case .blocked, .deleted: return nil
        }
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
            let context = Self.frontmostContext()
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
    private var correctionDeferral: Task<Void, Never>?
    private var correctionClear: Task<Void, Never>?

    private func bind() {
        coordinator.onFirstAudio = { [weak self] in self?.microphoneIsHearing() }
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
                // words have to be readable before they collapse. Under Reduce
                // Motion nothing plays, so there is nothing to wait for.
                let hold = if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    0.0
                } else if self.coordinator.correctionSegments.isEmpty {
                    Self.correctionHold
                } else {
                    CorrectionView.total + 0.35
                }
                self.correctionHoldUntil = Date().addingTimeInterval(hold)
                // Clear it ourselves once the sweep has run, so the pill does not
                // carry the last dictation's words into the next one.
                self.correctionClear?.cancel()
                self.correctionClear = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(hold))
                    guard !Task.isCancelled, let self, self.coordinator.partialTranscript.isEmpty else { return }
                    self.clearCorrection()
                }
            }
            .store(in: &cancellables)
    }

    private func clearCorrection() {
        hud.model.partial = ""
        hud.model.corrected = ""
        hud.model.correction = []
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
        if state.isTerminal { warmEngines.prewarmNext() }

        // The stop chime waits for the mic to close. Played at key-up it was
        // recorded over the last word, and through speakers it read as the user
        // still talking, which held the mic open longer.
        if case .finalizing = previousState {
            switch state {
            case .transcribing, .done(.silent): earcons.play(.stop)
            default: break
            }
        }

        switch state {
        case .idle:
            setPill(.idleDot)
            drainDeferredPill()

        case .warming:
            // Before this dictation changes the field: if it goes where the last
            // one went, re-read that spot now (§4.3 "and at next dictation").
            learning.dictationWillBegin()
            correctionDeferral?.cancel()
            correctionDeferral = nil
            correctionHoldUntil = .distantPast
            // The last dictation's words must not wait out their hold in this one.
            correctionClear?.cancel()
            correctionClear = nil
            clearCorrection()
            sessionStartedAt = Date()
            ParakeetModel.prewarmIfSelected()
            TranscribeNative.prewarmIfSelected()
            waitingForMicrophone = FirstBufferWatchdog.cueWaitsForAudio()
            if !waitingForMicrophone { earcons.play(.start) }
            hud.repositionToActiveScreen()
            setPill(listeningPill(locked: false))
            startElapsedTimer()

        case .recording(let locked):
            if case .recording(false) = previousState, locked {
                earcons.play(.lock)
            }
            setPill(listeningPill(locked: locked))

        case .finalizing:
            stopElapsedTimer()
            setPill(.processing)
            armSlowTimer()

        case .transcribing, .inserting:
            // The microphone is free again, so the next press can find one ready.
            warmEngines.prewarmNext()
            setPill(.processing)

        case .done(let outcome):
            clearSlowTimer()
            if outcome == .inserted, let text = coordinator.lastResult {
                let app = NSWorkspace.shared.frontmostApplication
                learning.didInsert(text, targetPID: app?.processIdentifier, bundleID: app?.bundleIdentifier)
            }
            // The text has already landed; only defer the pill if a live
            // correction sweep is still playing across it.
            let remaining = correctionHoldUntil.timeIntervalSinceNow
            if remaining > 0 {
                correctionDeferral?.cancel()
                correctionDeferral = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(remaining))
                    guard !Task.isCancelled else { return }
                    self?.handleOutcome(outcome)
                }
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
            drainDeferredPill()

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

    /// Notices and learned-word toasts about background events wait until the
    /// pill returns to rest (`.idleDot` / `.hidden`), never overwriting a live
    /// session, terminal check, error chip, or visible Undo toast.
    private var pendingNotice: (message: String, seconds: TimeInterval, sound: EarconPlayer.Earcon?)?
    private var pendingLearned: EditLearningCoordinator.Learned?
    /// What Undo on the visible toast would remove.
    private var shownLearned: EditLearningCoordinator.Learned?

    private var pillIsResting: Bool {
        hud.model.state == .idleDot || hud.model.state == .hidden
    }

    private func announceSmartRestoredIfNeeded() {
        let key = "shouldAnnounceSmartRestored"
        guard UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.removeObject(forKey: key)
        // Queued so bind()'s initial .idle replay drains it rather than stomping it.
        pendingNotice = ("Smart transcription is back on — the model does the formatting itself now.", 5.0, nil)
    }

    private func showBackgroundNotice(_ message: String, for seconds: TimeInterval, sound: EarconPlayer.Earcon?) {
        pendingNotice = (message, seconds, sound)
        drainDeferredPill()
    }

    private func showLearned(_ learned: EditLearningCoordinator.Learned) {
        pendingLearned = pendingLearned.map { $0.merging(learned) } ?? learned
        drainDeferredPill()
    }

    /// Shows the next queued learned toast (first) or background notice once
    /// both the session and the pill are quiet.
    private func drainDeferredPill() {
        guard coordinator.state.isAtRest, pillIsResting, Date() >= correctionHoldUntil else { return }
        if let learned = pendingLearned {
            pendingLearned = nil
            shownLearned = learned
            setPill(.learned(term: learned.headline, more: learned.entries.count - 1))
            dismissAfter(JotMotion.Dwell.learnedToast)
        } else if let notice = pendingNotice {
            pendingNotice = nil
            showNotice(notice.message, for: notice.seconds, sound: notice.sound)
        }
    }

    private func showNotice(_ message: String, for seconds: TimeInterval, sound: EarconPlayer.Earcon?) {
        if let sound { earcons.play(sound) }
        setPill(.notice(message))
        dismissAfter(seconds)
    }

    private func showError(_ message: String) {
        setPill(.error(message))
        dismissAfter(6.0)
    }

    private func dismissAfter(_ seconds: TimeInterval) {
        dismissTask?.cancel()
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            self.shownLearned = nil
            // Re-derive from coordinator state — a hardcoded .idleDot after the
            // 9-min cap warning stranded a hot mic behind the resting dot.
            self.setPill(self.restingPill(for: self.coordinator.state))
            self.drainDeferredPill()
        }
    }

    /// The mic can hear now, so say so: the cue `.warming` held back.
    private func microphoneIsHearing() {
        guard waitingForMicrophone else { return }
        waitingForMicrophone = false
        switch coordinator.state {
        case .warming, .recording:
            earcons.play(.start)
            setPill(restingPill(for: coordinator.state))
        default:
            break // released before the headset opened
        }
    }

    private func listeningPill(locked: Bool) -> PillState {
        waitingForMicrophone ? .notice("Starting your headset's mic…") : .listening(locked: locked)
    }

    private func restingPill(for state: DictationState) -> PillState {
        switch state {
        case .warming: return listeningPill(locked: false)
        case .recording(let locked): return listeningPill(locked: locked)
        case .finalizing, .transcribing, .inserting: return .processing
        default: return .idleDot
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
        case (true, true): return "Reverted learned changes to \u{2018}\(entry.term)\u{2019}"
        case (true, false): return "Turned off casing for \u{2018}\(entry.term)\u{2019}"
        case (false, true): return "Removed learned spelling rule for \u{2018}\(entry.term)\u{2019}"
        case (false, false): return "Removed \u{2018}\(entry.term)\u{2019} from your dictionary"
        }
    }

    // MARK: - Timers

    private func startElapsedTimer() {
        hud.model.elapsed = 0
        elapsedTask?.cancel()
        elapsedTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self, let startedAt = self.sessionStartedAt else { return }
                self.hud.model.elapsed = Date().timeIntervalSince(startedAt)
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTask?.cancel()
        elapsedTask = nil
    }

    private func armSlowTimer() {
        slowTask?.cancel()
        slowTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(TimeoutPolicy.slowStateUI))
            guard !Task.isCancelled else { return }
            self?.hud.model.slow = true
        }
    }

    private func clearSlowTimer() {
        slowTask?.cancel()
        slowTask = nil
        hud.model.slow = false
    }

    // MARK: - Copy

    private static func copy(for failure: DictationFailure) -> String {
        let settings = SettingsStore()
        let name = settings.transcriptionProvider.displayName
        switch failure {
        case .network: return "Couldn't reach \(name) — saved to History"
        case .localModel: return "\(name) couldn't transcribe that — saved to History"
        case .auth:
            return !settings.hasTranscriptionKey
                ? "Add your \(name) API key in Settings — recording saved to History"
                : "API key isn't working — saved to History"
        case .modelAccess: return "\(MenuBarStatus.modelRefusedLine). Saved to History"
        case .badRequest: return "\(name) rejected the request — saved to History"
        case .rateLimited: return "Rate limited — History will retry it shortly"
        case .noMicrophone: return "No microphone found — connect one to dictate"
        case .quotaExhausted: return "Out of quota or credit on your \(name) key — saved to History"
        case .timeout: return "Timed out — saved to History"
        case .validation:
            // A local model has one fixed set of languages and answers anything
            // else with nothing. Retrying it says the same thing again.
            return settings.transcriptionProvider.isOnDevice
                ? "\(name) found no words — it may not know this language. Saved to History"
                : "Couldn't transcribe — saved to History"
        case .safetyBlocked: return "The API declined this one — saved to History"
        case .noAudio: return "Mic didn't start in time — try again"
        case .audio: return "Mic didn't start — try again"
        case .storage: return "Disk problem — couldn't save the audio"
        }
    }
}
