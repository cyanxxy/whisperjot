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
    private lazy var microphoneCheck = MicrophoneCheck(
        canStart: { [weak self] in self?.coordinator.state.isAtRest == true },
        onActivity: { [warmEngines] in warmEngines.checkingMicrophone = $0 }
    )
    private let speechDetector = SileroSpeechDetector()
    private let engine = EventTapEngine(key: .fn)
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
    // Apple ContinuousClock and Instant.duration(to:), checked 2026-12-27.
    // The timer and cancel cue must agree even if the wall clock changes.
    private var sessionStartedAt: ContinuousClock.Instant?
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
                gemini: gemini, others: ProviderServices.transcriptionServices()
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
            }
        )
    }

    private var needsOnboarding: Bool { !SettingsStore().hasCompletedOnboarding }

    func reopen() {
        if onboardingWindow != nil || needsOnboarding {
            presentOnboarding()
        } else {
            openSettings()
        }
    }

    func start() {
        applyHotkeySettings()
        refreshSpeechLanguage()
        if SettingsStore().speechGate { Task { [speechDetector] in await speechDetector.prepare() } }
        // Intents flow through one AsyncStream consumed sequentially — independent
        // Task hops have no ordering guarantee under load (audit L35).
        let (intentStream, continuation) = AsyncStream.makeStream(of: (HotkeyIntent, Int).self)
        coordinator.onHotkeyState = { [engine] cancelPress, endedPress in
            engine.updateSession(cancelPress: cancelPress, endedPress: endedPress)
        }
        engine.onIntent = { intent, press in
            continuation.yield((intent, press))
        }
        Task { @MainActor [weak self] in
            for await (intent, press) in intentStream {
                guard let self else { break }
                // The setup meter must never open a second capture or send
                // the test phrase through the user's transcription service.
                if intent == .begin, self.microphoneCheck.isActive, self.coordinator.state.isAtRest {
                    self.engine.resetGrammar(press: press)
                    continue
                }
                let accepted = self.coordinator.handle(intent, press: press)
                if !accepted, intent == .begin {
                    // A refused begin is a dictation that did not happen, so it
                    // gets the same error earcon any other failure would: the
                    // coordinator's hint explains it, but the user is usually
                    // looking at the app they are dictating into, not the pill.
                    self.earcons.play(.error)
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
            let account = note.userInfo?["account"] as? String
            Task { @MainActor in
                self?.applySettingChange(key: key, account: account)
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
                    guard let self, name == NSApplication.didBecomeActiveNotification
                        || self.permissionPoll != nil || self.lastGap == .accessibilitySomeApps else { return }
                    if name == NSApplication.didBecomeActiveNotification { self.refreshSpeechLanguage() }
                    self.recheckPermissions()
                }
            }
        }

        // NSWorkspace willSleepNotification and didWakeNotification (Apple,
        // checked 2026-12-26). Handle both on the main queue in delivery order.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.coordinator.prepareForSleep() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.coordinator.didWake() }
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

        #if DEBUG
        // Building locally must not consume the installed copy's first launch.
        let newInstallation = false
        #else
        let newInstallation = OnboardingPolicy.recordInstallation(
            at: Bundle.main.bundleURL, build: Bundle.main.buildNumber
        )
        #endif
        let completed = SettingsStore().hasCompletedOnboarding
        if let step = OnboardingPolicy.launchStep(
            completed: completed, savedStep: OnboardingPolicy.savedStep(),
            accessibilityTrusted: AccessibilityTrust.isTrusted, newInstallation: newInstallation
        ) {
            presentOnboarding(at: step)
            // Returning users can carry on dictating with their existing setup.
            if completed { activateEngine() } else { refreshStatus() }
        } else {
            activateEngine()
        }

        if FnUsageAdvisor.karabinerIsPresent() {
            Log.hotkey.warning("Karabiner-Elements detected — fn capture may conflict")
        }
    }

    /// True once engine.start() has succeeded — status-line rewrites must never
    /// paint "Ready" over an unstarted engine's attention message.
    private var engineActive: Bool { engine.state == .running }

    // Apple HIG Privacy and AVCaptureDevice.authorizationStatus, 2026-12-30.
    // Leave requests to the explicit permission actions in setup or the menu.
    private var shortcutAuthorized: Bool {
        OnboardingPolicy.canEnableShortcut(
            accessibility: AccessibilityTrust.grant,
            microphoneAuthorized: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        )
    }

    private func activateEngine() {
        guard shortcutAuthorized else {
            if engineActive, coordinator.state.isAtRest { engine.stop() }
            refreshStatus()
            return
        }
        if engine.start() {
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

    private var languageCheck: Task<Void, Never>?
    private var installedSpeechLanguage: Locale?

    /// The framework can be present without the language. Check again when
    /// returning from Settings, including changes made outside this app.
    private func refreshSpeechLanguage() {
        languageCheck?.cancel()
        let store = SettingsStore()
        guard store.transcriptionProvider == .appleSpeech, AppleSpeech.isAvailable else {
            installedSpeechLanguage = nil
            languageCheck = nil
            return
        }
        let requested = store.appleSpeechLocale ?? .current
        languageCheck = Task { [weak self] in
            let ready = await AppleSpeech.languageReady(for: requested)
            guard !Task.isCancelled, store.transcriptionProvider == .appleSpeech,
                  requested == (store.appleSpeechLocale ?? .current) else { return }
            self?.installedSpeechLanguage = ready ? requested : nil
            self?.refreshStatus()
        }
    }

    private var serviceReady: Bool {
        let store = SettingsStore()
        guard let provider = store.selectedProvider else { return false }
        return store.isProviderReady(provider,
            appleSpeechReady: installedSpeechLanguage == (store.appleSpeechLocale ?? .current))
    }

    private func currentSetupGap() -> SetupGap? {
        SetupGap.first(
            accessibility: AccessibilityTrust.grant,
            engineActive: engineActive,
            microphoneAuthorized: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            hasAPIKey: serviceReady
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
        let watching = lastGap?.isPermission == true && lastGap != .accessibilitySomeApps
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
        guard coordinator.state.isAtRest else { return }
        if engineActive, !shortcutAuthorized {
            engine.stop()
            refreshStatus()
        } else if !engineActive, onboardingWindow == nil, shortcutAuthorized,
                  engine.state != .permissionDenied || AccessibilityTrust.canPostEvents {
            Log.hotkey.info("Permissions granted — starting the dictation key")
            activateEngine()
        } else {
            refreshStatus()
        }
    }

    /// The menu's setup item: go straight to whatever is missing.
    func fixSetup() {
        switch currentSetupGap() {
        case .accessibility, .keyInactive: showSetupStep(.accessibility)
        case .microphone: showSetupStep(.microphone)
        case .accessibilitySomeApps: AccessibilityTrust.openSettings()
        case .apiKey: openSettings(section: "transcription")
        case nil: refreshStatus()
        }
    }

    /// Menu and Settings use the same permission explanations, rechecks
    /// and confirmed reset actions as first launch.
    private func showSetupStep(_ step: OnboardingStep) {
        if let onboardingWindow {
            onboardingWindow.showWindow(nil)
            NSApp.activate()
            NotificationCenter.default.post(name: .onboardingJumpToScreen, object: step)
        } else if step != .welcome, SettingsStore().hasCompletedOnboarding {
            presentOnboarding(at: .done, repair: step)
        } else {
            presentOnboarding(at: step)
        }
    }

    /// - Parameter resuming: pick up at the step it was closed on. Setup the
    ///   user asked to run again starts from the top instead.
    func presentOnboarding(resuming: Bool = true) {
        presentOnboarding(at: resuming ? OnboardingPolicy.savedStep() : .welcome)
    }

    private func presentOnboarding(at step: OnboardingStep, repair: OnboardingStep? = nil) {
        guard onboardingWindow == nil else {
            onboardingWindow?.showWindow(nil)
            NSApp.activate()
            return
        }
        let window = OnboardingWindowController(
            start: step, repair: repair,
            microphoneCheck: microphoneCheck,
            onFinished: { [weak self] in
                guard let self else { return }
                SettingsStore().setHasCompletedOnboarding(true)
                self.onboardingWindow?.close()
            },
            onClosed: { [weak self] in
                guard let self else { return }
                self.microphoneCheck.stop()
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

    func selectMicrophone(_ id: AudioDeviceID) {
        if microphoneCheck.phase != .idle {
            microphoneCheck.choose(id)
        } else if !AudioInputDevices.setDefault(id: id) {
            showBackgroundNotice("Couldn’t switch microphones. Check your Mac’s sound settings.", for: 4.0, sound: nil)
        }
    }

    func applyHotkeySettings() {
        let settings = SettingsStore()
        engine.setKey(settings.hotkeyKey)
        engine.setDoubleTapLockEnabled(settings.doubleTapLockEnabled)
    }

    private func applySettingChange(key: String?, account: String?) {
        switch key {
        case "transcriptionProvider", "appleSpeechLocale", "appleSpeechInstalled":
            refreshSpeechLanguage()
        default: break
        }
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
            if !engineActive || !shortcutAuthorized { activateEngine() }
            else { refreshStatus() }
        case "apiKey", "microsoftResourceReady", "transcriptionProvider", "parakeetVariant", "ggufModel",
             "tinyASRSelection", "tinyASRPackInstalled", "tinyASRPackRemoved":
            if key?.hasPrefix("tinyASR") == true && SettingsStore().selectedProvider != .tinyASR { return }
            // Save and delete keep `hasKey` current before they post this. A
            // service switch asks the same question of the other service's key.
            // Parakeet and GGUF load as soon as chosen (or release when another
            // service is picked), so the first dictation is not the slow one.
            ParakeetModel.prewarmIfSelected()
            TranscribeNative.prewarmIfSelected()
            TinyASRRuntime.prewarmIfSelected()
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
                // Local downloads also publish "apiKey". They cannot lift a
                // cloud account hold, nor can a save for another service.
                let selected = SettingsStore().selectedProvider
                let replaced = account != nil && selected?.keychainAccount?.rawValue == account
                let trigger: RetryQueue.DrainTrigger = replaced || (key == "microsoftResourceReady" && selected == .microsoft)
                    ? .apiKeyChanged : .transcriptionConfigChanged
                Task {
                    guard SettingsStore().selectedProvider == selected else { return }
                    await retryQueue?.drain(trigger: trigger)
                }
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
        case "microsoftResource":
            refreshStatus()
        case "endpointOverride", "transcribeModelOverride",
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
            guard let self, !pendingWarnings.contains(message) else { return }
            pendingWarnings.append(message)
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
            case .openRouterLimit(let budget, _):
                message = budget.guidance + ", then retry in History."
            case .accountAction:
                message = "Check your account access or credit balance, then retry in History."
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
                    guard let selection = DictationContext.manualRetrySelection() else {
                        self?.showNotice("Choose a service in Settings → Transcription", for: 4.0, sound: nil)
                        return
                    }
                    Task { @MainActor [weak self] in
                        guard let self, let queue = self.retryQueue else { return }
                        if let notice = Self.retryNotice(for: await queue.retrySingle(record, selection: selection)) {
                            self.showNotice(notice.message, for: notice.seconds, sound: notice.sound)
                        }
                    }
                },
                onCorrect: { [weak self] record, original, text in
                    guard let self else { return false }
                    guard self.historyStore?.updateTranscript(of: record, to: text) == true else {
                        self.showNotice("Couldn't save that fix — the original text is unchanged", for: 3.0, sound: nil)
                        return false
                    }
                    if let learned = self.learning.learnFromFix(original: original, corrected: text) {
                        self.showLearned(learned)
                    }
                    return true
                },
                onDeleteAllHistory: { [weak self] in
                    guard let self else { return }
                    let active = self.coordinator.activeSessionFolder
                    let removed = self.historyStore?.deleteAll(removeFolders: true, sparing: active)
                        ?? HistoryStore.sweepRecordingFolders(sparing: active)
                    if !removed {
                        self.showNotice("Couldn't delete all of History — try again", for: 3.0, sound: nil)
                    }
                    self.coordinator.clearLastResult()
                    self.learning.stop()
                    LearningStore().reset()
                },
                onRunSetup: { [weak self] step in self?.showSetupStep(step) },
                dictationKeyLive: { [weak self] in self?.engineActive ?? false }
            )
        }
        mainWindow?.show(section: section)
    }

    private static func retryNotice(for outcome: RetryQueue.RetryOutcome) -> (message: String, seconds: TimeInterval, sound: EarconPlayer.Earcon?)? {
        switch outcome {
        case .recovered: return ("Transcribed again — the new text is in History", 3.0, .success)
        case .recoveredPartly: return ("Transcribed again — some words may still be missing", 4.0, nil)
        case .waitingForOriginalService: return ("Retry failed. The original service and retry settings are unchanged.", 5.0, nil)
        case .queuedForNetwork: return ("Still offline — will retry automatically when you're back", 4.0, nil)
        case .offline: return ("You're offline — try again when you're back. Your text is unchanged", 4.0, nil)
        case .busy: return ("Already retrying your queued dictations…", 2.5, nil)
        case .inFlight: return ("Still finishing this one — try again in a moment", 2.5, nil)
        case .failed: return ("Retry didn't work — the row has the details", 3.0, nil)
        case .saveFailed: return ("Couldn't save the retry. Recording kept in History.", 3.0, nil)
        case .failedKeptText: return ("Retry didn't work — your original text is unchanged", 3.0, nil)
        case .keptCorrection: return ("Kept your fix — the retry finished after you edited it", 3.0, nil)
        case .audioGone(let hasText):
            return (hasText
                ? "Audio unavailable — your text is unchanged"
                : "Audio unavailable — check the recording in History", 4.0, nil)
        case .blocked, .deleted: return nil
        }
    }

    /// UI-initiated hands-free session (idle-dot click, menu item). Note: the
    /// hotkey engine's grammar stays idle for these, so ending the session is via
    /// the pill's stop button or a press-and-release of the dictation key.
    func startHandsFree() {
        guard !microphoneCheck.isActive else {
            presentOnboarding()
            return
        }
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
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await coordinator.pasteLast(in: Self.frontmostContext())
            // A recording may have started while the paste was waiting. Keep Stop visible.
            guard coordinator.state.isAtRest else { return }
            switch result {
            case .busy, .delivered(.inserted):
                break
            case .unavailable:
                showNotice("Nothing to paste — check History or dictate again", for: 2.5, sound: nil)
            case .delivered(.frontmostChanged):
                showNotice("Delivery interrupted — copy the full text from History", for: 3.0, sound: nil)
            case .delivered(.fellBackToClipboard):
                showNotice("Copied — press ⌘V to paste", for: 3.0, sound: nil)
            case .delivered(.blockedSecureField):
                showNotice("Secure input is on — can't paste here", for: 3.0, sound: nil)
            }
        }
    }

    // MARK: - State → HUD/earcons (frame-synced: sound fires on the same tick)

    /// Matches GeminiSweep's duration — the finished sentence stays up exactly
    /// as long as the sweep across it takes.
    private static let correctionHold: TimeInterval = 1.5
    // Keep the hold and the warning queue on the same clock as Task.sleep.
    // Apple ContinuousClock.Instant.advanced(by:) and Task.sleep(for:), 2026-12-27.
    private var correctionHoldUntil = ContinuousClock.now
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
                if text.isEmpty, ContinuousClock.now < self.correctionHoldUntil { return }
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
                self.correctionHoldUntil = ContinuousClock.now.advanced(by: .seconds(hold))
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
            correctionHoldUntil = ContinuousClock.now
            // The last dictation's words must not wait out their hold in this one.
            correctionClear?.cancel()
            correctionClear = nil
            clearCorrection()
            sessionStartedAt = ContinuousClock.now
            ParakeetModel.prewarmIfSelected()
            TranscribeNative.prewarmIfSelected()
            TinyASRRuntime.prewarmIfSelected()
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
            let remaining = ContinuousClock.now.duration(to: correctionHoldUntil)
            if remaining > .zero {
                correctionDeferral?.cancel()
                correctionDeferral = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: remaining)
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
            if let startedAt = sessionStartedAt, startedAt.duration(to: ContinuousClock.now) > JotMotion.silentCancelWindow {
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
            showNotice("Delivery interrupted — copy the full text from History", for: 5.0, sound: nil)
        case .heldForSecureField:
            showNotice("Secure input is on — saved to History", for: 4.0, sound: nil)
        case .queuedForRetry:
            let message = coordinator.queuedForSleep
                ? "Your Mac slept — dictation saved to History"
                : "You're offline — saved to History"
            showNotice(message, for: 4.0, sound: nil)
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
        if case .notice(let message, _) = state, coordinator.state == .recording(locked: true) {
            // Coaching and headset startup can overlap a hands-free session.
            hud.model.state = .notice(message, locked: true)
        } else if case .idleDot = state, !SettingsStore().showIdleIndicator {
            hud.model.state = .hidden
        } else {
            hud.model.state = state
        }
        if case .processing = state {} else {
            hud.model.slow = false
        }
    }

    // Keep one of each missing-words warning in arrival order. A background
    // completion or another quick dictation must not erase the first warning.
    private var pendingWarnings: [String] = []
    private var pendingNotice: (message: String, seconds: TimeInterval, sound: EarconPlayer.Earcon?)?
    private var pendingLearned: EditLearningCoordinator.Learned?
    /// The batch targeted by Undo on the visible toast.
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

    /// Warn about incomplete text before learning or background updates.
    private func drainDeferredPill() {
        guard coordinator.state.isAtRest, pillIsResting, ContinuousClock.now >= correctionHoldUntil else { return }
        if !pendingWarnings.isEmpty {
            showNotice(pendingWarnings.removeFirst(), for: JotMotion.Dwell.missingWords, sound: nil)
        } else if let learned = pendingLearned {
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
        let undone = learning.undo(learned)
        showNotice(Self.undoLearnedNotice(for: undone), for: JotMotion.Dwell.undoConfirmation, sound: nil)
    }

    private static func undoLearnedNotice(for learned: EditLearningCoordinator.Learned) -> String {
        guard !learned.entries.isEmpty else { return "No learned changes left to undo" }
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
        hud.model.elapsed = .zero
        elapsedTask?.cancel()
        elapsedTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self, let startedAt = self.sessionStartedAt else { return }
                self.hud.model.elapsed = startedAt.duration(to: ContinuousClock.now)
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
        case .rateLimited: return "Rate limited — recording saved to History"
        case .noMicrophone: return "No microphone found — connect one to dictate"
        case .quotaExhausted:
            return settings.transcriptionProvider == .gemini
                ? "Check Gemini billing, account access and quota — saved to History"
                : "Out of quota or credit on your \(name) key — saved to History"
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
