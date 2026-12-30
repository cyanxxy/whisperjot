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
import JotCore
import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    // No default binding. The recorder owns this preference (2.4.0,
    // Name.swift and Recorder.swift, checked 2026-12-30).
    static let pasteLastTranscript = Self("pasteLastTranscript")
}

// AppKit only ever calls a delegate on the main thread, and every member here
// touches NSApp or the controllers it owns; saying so is what lets the URL
// dispatch hand `self` to a main-actor Task without a data-race warning.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItemController: StatusItemController?
    private var dictationController: DictationController?
    private var instanceLock: FileHandle?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Older versions have no lock. Respect a running copy, but two new
        // launches can both be visible before either has finished launching
        // (NSRunningApplication.isFinishedLaunching, Apple, 2026-12-30).
        let bundleID = Bundle.main.bundleIdentifier ?? "com.ammaar.jot"
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        do {
            instanceLock = try FileLayout.acquireInstanceLock()
        } catch {
            Log.session.error("Couldn’t claim the data folder: \(error)")
        }
        guard instanceLock != nil, !others.contains(where: { $0.isFinishedLaunching }) else {
            Log.session.warning("Data folder unavailable or another instance is already running — quitting this one")
            NSApp.terminate(nil)
            return
        }
        // The launch-triggering GURL Apple event arrives BETWEEN will- and
        // didFinishLaunching — registering in did- silently dropped any
        // jot:// URL that cold-launched the app (production pass 2).
        registerURLHandler()
        // Before ANYTHING reads the Keychain, defaults, or History: carry over
        // everything from the app's pre-rename identities.
        IdentityMigration.runIfNeeded()
        // AFTER IdentityMigration: smartFormatting has to be pulled out of the
        // old defaults domain before this reads it.
        FormattingSettingsMigration.runIfNeeded()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // An accessory app does not reliably adopt CFBundleIconFile for the
        // standard About panel — it showed the generic placeholder. Load it
        // from the bundle explicitly.
        if let iconURL = Bundle.main.url(forResource: AppIdentity.iconName, withExtension: "icns"),
           let icon = NSImage(contentsOf: iconURL) {
            NSApp.applicationIconImage = icon
            Log.ui.info("app icon set from \(iconURL.lastPathComponent, privacy: .public) size \(icon.size.width, format: .fixed(precision: 0))")
        } else {
            Log.ui.error("app icon NOT set — url: \(Bundle.main.url(forResource: AppIdentity.iconName, withExtension: "icns")?.path ?? "nil", privacy: .public)")
        }
        FontLoader.registerBundledFonts()
        let controller = DictationController()
        statusItemController = StatusItemController(
            onOpenHistory: { [weak controller] in controller?.openHistory() },
            onRunSetup: { [weak controller] in controller?.presentOnboarding(resuming: false) },
            onSelectMicrophone: { [weak controller] id in controller?.selectMicrophone(id) },
            onPasteLast: { [weak controller] in controller?.pasteLastTranscript() },
            onOpenSettings: { [weak controller] in controller?.openSettings() },
            onToggleHandsFree: { [weak controller] in controller?.toggleHandsFree() },
            onOpenAbout: { [weak controller] in controller?.openSettings(section: "about") },
            onFixSetup: { [weak controller] in controller?.fixSetup() }
        )
        controller.onMenuBarStatus = { [weak self] status in
            self?.statusItemController?.apply(status)
        }
        controller.start()
        dictationController = controller
        // KeyboardShortcuts 2.4.0 events(for:), checked 2026-12-30.
        // Held keys can repeat. Paste only on release.
        Task { @MainActor [weak controller] in
            for await event in KeyboardShortcuts.events(for: .pasteLastTranscript) where event == .keyUp {
                guard let controller else { return }
                controller.pasteLastTranscript()
            }
        }
        AppUpdater.shared?.start()
        // Replay any jot:// URL that cold-launched the app.
        for url in pendingLaunchURLs { dispatch(url) }
        pendingLaunchURLs.removeAll()
        Log.session.info("\(AppIdentity.displayName, privacy: .public) launched (build \(Bundle.main.buildNumber, privacy: .public))")
    }

    // AppKit applicationShouldHandleReopen (2026-12-30). Opening the app
    // again from Finder should have a visible result even with no Dock icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard !hasVisibleWindows, let dictationController else { return true }
        dictationController.reopen()
        return false
    }

    /// The app menu's Settings… command (⌘,).
    func openSettings() {
        dictationController?.openSettings()
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    /// Cmd-Q mid-recording: finalize so the CAF is complete and the words are
    /// recoverable at next launch — never silently strand a live session.
    /// The stop and meta write are async, so `.terminateNow` killed the process
    /// before either ran. Wait for them (never for the network), capped so a
    /// wedged audio engine can never block quitting.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        dictationController?.coordinator.beginTermination()
        guard let controller = dictationController, controller.needsTerminationGrace else {
            return .terminateNow
        }
        terminationReplied = false
        Task { @MainActor [weak self] in
            await controller.prepareForTermination()
            self?.replyToTermination(timedOut: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.terminationGrace) { [weak self] in
            self?.replyToTermination(timedOut: true)
        }
        return .terminateLater
    }

    /// Release the GGUF model before anything static is torn down.
    ///
    /// ggml's Metal teardown asserts its residency sets are empty
    /// (`GGML_ASSERT([rsets->data count] == 0)` in `ggml-metal-device.m`), and
    /// a loaded session still holds buffers — so a quit with a GGUF model
    /// resident aborts the process. Observed directly: the same probe that
    /// transcribes cleanly ends with signal 6 until the session is freed.
    ///
    /// Hex hits this too and answers it by ending with `_exit` so no static
    /// destructor ever runs (`desktop/process_exit.rs`). Freeing is enough on
    /// the clean path — measured — so that is the normal route here, and
    /// `_exit` is kept for the case freeing cannot cover: a native run that
    /// is wedged, which cannot be aborted on Metal and would otherwise hang
    /// the quit or abort it. Nothing is lost by it; settings, meta and
    /// History are written atomically when they change, and the recording's
    /// own drain has already run by this point.
    func applicationWillTerminate(_ notification: Notification) {
        // Restore the clipboard now while this process can still fulfill promises.
        PasteInserter.shared.restoreNow()

        let freed = DispatchSemaphore(value: 0)
        Task.detached {
            await TranscribeNative.releaseModel()
            freed.signal()
        }
        if freed.wait(timeout: .now() + Self.modelReleaseGrace) == .timedOut {
            Log.session.error("GGUF model did not release in time — ending the process directly")
            // Flush first: `_exit` runs no atexit handlers.
            fflush(stdout)
            fflush(stderr)
            _exit(0)
        }
    }

    /// How long quitting waits for the model to let go of its Metal buffers.
    /// Freeing a session is bookkeeping, not inference, so this is generous.
    private static let modelReleaseGrace: DispatchTimeInterval = .milliseconds(750)

    /// Hard cap on the quit wait: a long HAL drain is ~hundreds of ms.
    private static let terminationGrace: TimeInterval = 2
    private var terminationReplied = false

    private func replyToTermination(timedOut: Bool) {
        guard !terminationReplied else { return }
        terminationReplied = true
        if timedOut {
            Log.session.error("termination grace expired — quitting with the recording as-is")
        }
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    /// URL scheme — Raycast/Shortcuts automation + headless UI checks:
    /// settings[/general|dictation|transcription|privacy|advanced|about] | history | dictionary
    ///   | onboarding[/<step name, e.g. tryIt, or position>] | start-hands-free | stop | toggle | cancel
    /// Registered via NSAppleEventManager in willFinishLaunching — the
    /// NSApplicationDelegate application(_:open:) path is not delivered under SwiftUI App.
    func registerURLHandler() {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURL(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    /// URLs that arrived before the controller existed (cold launch via URL) —
    /// replayed at the end of didFinishLaunching.
    private var pendingLaunchURLs: [URL] = []

    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let urlString = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: urlString) else { return }
        guard dictationController != nil else {
            pendingLaunchURLs.append(url)
            return
        }
        dispatch(url)
    }

    private func dispatch(_ url: URL) {
        let command = url.host ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let section = url.pathComponents.count > 1 ? url.pathComponents[1] : nil
        Log.session.info("URL command: \(command, privacy: .public)")
        Task { @MainActor [weak self] in
            switch command {
            case "settings":
                self?.dictationController?.openSettings(section: section)
            case "history": self?.dictationController?.openHistory()
            case "dictionary": self?.dictationController?.openDictionary()
            case "onboarding":
                self?.dictationController?.presentOnboarding(resuming: false)
                if let section, let step = OnboardingStep(deepLink: section) {
                    // A freshly created window hasn't subscribed yet — give the
                    // flow view one beat before the jump (automation hook).
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        NotificationCenter.default.post(name: .onboardingJumpToScreen, object: step)
                    }
                }
            case "start-hands-free": self?.dictationController?.startHandsFree()
            case "stop": self?.dictationController?.coordinator.handle(.finalize)
            // One link to bind to one key or button (a Stream Deck, a mouse
            // button): start and stop each needed to know which was due.
            case "toggle": self?.dictationController?.toggleHandsFree()
            // What Esc does, for a launcher or a foot pedal that cannot press it.
            case "cancel": self?.dictationController?.coordinator.handle(.cancel)
            #if DEBUG
            // jot://set/<key>/<true|false> — flips a boolean setting through
            // the REAL SettingsStore setter (and its change notification), so the
            // live-update path can be exercised headlessly. Debug builds only.
            case "set":
                let parts = url.pathComponents
                if parts.count >= 3, let value = Bool(parts[2]) {
                    Self.applyDebugSetting(key: parts[1], value: value)
                }
            #endif
            default: Log.session.warning("unknown URL: \(url.absoluteString, privacy: .public)")
            }
        }
    }

    #if DEBUG
    private static func applyDebugSetting(key: String, value: Bool) {
        let settings = SettingsStore()
        switch key {
        case "showIdleIndicator": settings.setShowIdleIndicator(value)
        case "soundsEnabled": settings.setSoundsEnabled(value)
        case "doubleTapLock": settings.setDoubleTapLock(value)
        case "experimentalNoiseHandling": settings.setExperimentalNoiseHandling(value)
        case "pasteWaitsForRead": settings.setPasteWaitsForRead(value)
        case "submitsAfterInsert": settings.setSubmitsAfterInsert(value)
        case "smartTranscription": settings.setSmartTranscription(value)
        default: Log.session.warning("debug set: unknown key \(key, privacy: .public)")
        }
    }
    #endif

}

extension Bundle {
    var buildNumber: String {
        (infoDictionary?["CFBundleVersion"] as? String) ?? "0"
    }
}
