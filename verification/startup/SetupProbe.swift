// Compile the app's release launch and reopen decisions against a temporary
// bundle directory and isolated preferences. No access to TCC or Keychain.
import Foundation

extension OnboardingStep {
    var currentStep: OnboardingStep { self }
}

public enum HotkeyKey { case fn, rightOption }

public enum AccessibilityTrust {
    public enum Grant { case none, someApps, allApps }
    static var isTrusted = true
    static var canPostEvents = false
}

struct SettingsStore {
    static var completed = true
    var hasCompletedOnboarding: Bool { Self.completed }
    var hasTranscriptionKey: Bool { true }
}

typealias AudioDeviceID = UInt32
enum AudioInputDevices {
    static var selected = [AudioDeviceID]()
    static var allowsSwitch = true
    static func setDefault(id: AudioDeviceID) -> Bool {
        selected.append(id)
        return allowsSwitch
    }
}

final class Meter {
    enum Phase { case idle, listening, heard, failed }
    var isActive = false
    var phase = Phase.idle
    var chosen = [AudioDeviceID]()
    func choose(_ id: AudioDeviceID) { chosen.append(id) }
}

@main
final class SetupProbe {
    let bundle: URL
    let preferences: UserDefaults
    var build = "16"
    var onboardingWindow: OnboardingStep?
    var active = false
    var settingsOpened = false
    var dictationController: SetupProbe? { self }

    init(bundle: URL, preferences: UserDefaults) {
        self.bundle = bundle
        self.preferences = preferences
    }

    private func refreshStatus() {}
    private var warmEngines: SetupProbe { self }
    private func prewarmNext() {}
    private func announceSmartRestoredIfNeeded() {}
    private let microphoneCheck = Meter()
    private var notices = 0
    private func showBackgroundNotice(_ message: String, for seconds: TimeInterval, sound: String?) { notices += 1 }
    private func start() -> Bool {
        attempts += 1
        active = canStart
        return active
    }
    private var clock = ContinuousClock.now
    private var shortcutBackoff = OnboardingPolicy.ShortcutBackoff()
    /* activate */
    /* microphone menu */

    var attempts = 0
    var canStart = true
    var shortcutAuthorized = true
    var engineActive: Bool { active }
    var coordinator: SetupProbe { self }
    var engine: SetupProbe { self }
    enum State {
        case idle, stopped, permissionDenied, recording
        var isAtRest: Bool { self != .recording }
    }
    var state = State.idle
    func stop() { active = false }
    private var shortcutRepair = OnboardingPolicy.ShortcutRepair()
    /* permission checks */

    var keyStarting = false
    var snapshot: Bool?
    func read(dictationKeyLive: () -> Bool) -> Bool { dictationKeyLive() }
    func checkShortcut(_ screen: OnboardingStep, _ retry: Bool) -> Bool {
        checkSetupShortcut(from: screen, retry: retry)
    }
    /* refresh */

    func lateGrants() {
        for step in [OnboardingStep.tryIt, .done, .accessibility] {
            onboardingWindow = step
            active = false
            attempts = 0
            shortcutAuthorized = false
            recheckPermissions()
            precondition(!active && attempts == 0)
            shortcutAuthorized = true
            refresh(dictationKeyLive: { self.active }, screen: step)
            guard snapshot == true, active && attempts == 1 else {
                print("FAIL setup: late grant did not arm shortcut on \(step)")
                exit(1)
            }
            recheckPermissions()
            precondition(attempts == 1)
            state = .recording
            shortcutAuthorized = false
            recheckPermissions()
            precondition(active)
            state = .idle
            resumeSetupAtRest()
            precondition(!active)
            shortcutAuthorized = true
            canStart = false
            AccessibilityTrust.canPostEvents = false
            precondition(checkSetupShortcut(from: step, retry: false))
            precondition(!active && attempts == 2)
            recheckPermissions()
            precondition(attempts == 2)
            canStart = true
            AccessibilityTrust.canPostEvents = true
            recheckPermissions()
            precondition(active && attempts == 3)
            active = false
            onboardingWindow = .welcome
            precondition(!checkSetupShortcut(from: step, retry: true))
            recheckPermissions()
            precondition(!active && attempts == 3)
        }
        print("PASS setup: late grants, posting retry, revocation after recording and stale screens")
    }

    private func checkPickerAndBackoff() -> Bool {
        var passed = true
        for stage in [State.idle, .recording] {
            state = stage
            microphoneCheck.phase = .heard
            microphoneCheck.isActive = false
            AudioInputDevices.selected = []
            microphoneCheck.chosen = []
            selectMicrophone(42)
            if AudioInputDevices.selected != [42] || !microphoneCheck.chosen.isEmpty {
                print("FAIL setup: menu restarted a completed meter while \(stage)")
                passed = false
            }
        }
        microphoneCheck.phase = .listening
        microphoneCheck.isActive = true
        microphoneCheck.chosen = []
        selectMicrophone(7)
        precondition(microphoneCheck.chosen == [7])
        microphoneCheck.phase = .idle
        AudioInputDevices.allowsSwitch = false
        selectMicrophone(9)
        precondition(notices == 1)
        onboardingWindow = nil
        canStart = false
        active = false
        shortcutAuthorized = true
        attempts = 0
        state = .stopped
        recheckPermissions()
        clock += .seconds(2)
        recheckPermissions()
        if attempts != 1 {
            print("FAIL setup: a slow startup retried on the next permission poll")
            passed = false
        }
        AccessibilityTrust.canPostEvents.toggle()
        recheckPermissions()
        if attempts != 2 {
            print("FAIL setup: a posting grant did not reset a startup timeout")
            passed = false
        }
        for delay in [5, 15, 60, 60] {
            let before = attempts
            clock += .seconds(delay)
            clock -= .milliseconds(1)
            recheckPermissions()
            precondition(attempts == before)
            clock += .milliseconds(1)
            recheckPermissions()
            precondition(attempts == before + 1)
        }
        let before = attempts
        onboardingWindow = .accessibility
        canStart = true
        _ = checkSetupShortcut(from: .accessibility, retry: true)
        precondition(active && attempts == before + 1)
        if passed { print("PASS setup: menu input while idle and recording, timeout backoff, explicit repair and posting grant") }
        return passed
    }

    private func openSettings() { settingsOpened = true }
    private func presentOnboarding(at step: OnboardingStep) { onboardingWindow = step }
    private func presentOnboarding() { onboardingWindow = OnboardingPolicy.savedStep(in: preferences) }

    func launch() {
        active = false
        onboardingWindow = nil
        /* launch */
    }

    /* reopen */

    static func main() throws {
        let suite = "setup-probe-" + UUID().uuidString
        guard let preferences = UserDefaults(suiteName: suite) else { fatalError("missing test suite") }
        defer { preferences.removePersistentDomain(forName: suite) }
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let app = SetupProbe(bundle: root.appendingPathComponent("Installed.app"), preferences: preferences)
        let fm = FileManager.default
        try fm.createDirectory(at: app.bundle, withIntermediateDirectories: false)
        app.launch()
        precondition(app.onboardingWindow == .welcome && app.active)
        app.launch()
        precondition(app.onboardingWindow == nil && app.active)
        precondition(app.applicationShouldHandleReopen((), hasVisibleWindows: true))
        precondition(!app.settingsOpened)
        precondition(!app.applicationShouldHandleReopen((), hasVisibleWindows: false))
        precondition(app.settingsOpened)

        for (replacement, build) in [("reinstall", "16"), ("upgrade", "17")] {
            try fm.moveItem(at: app.bundle, to: root.appendingPathComponent(replacement))
            try fm.createDirectory(at: app.bundle, withIntermediateDirectories: false)
            app.build = build
            app.launch()
            precondition(app.onboardingWindow == (replacement == "reinstall" ? .welcome : nil))
            precondition(app.active)
        }

        SettingsStore.completed = false
        app.launch()
        precondition(app.onboardingWindow == .welcome && !app.active)
        OnboardingPolicy.saveStep(.howTo, in: preferences)
        app.launch()
        precondition(app.onboardingWindow == .howTo)
        AccessibilityTrust.isTrusted = false
        app.launch()
        precondition(app.onboardingWindow == nil)
        precondition(!app.applicationShouldHandleReopen((), hasVisibleWindows: false))
        precondition(app.onboardingWindow == .howTo)
        app.lateGrants()
        guard app.checkPickerAndBackoff() else {
            preferences.removePersistentDomain(forName: suite)
            exit(1)
        }
        try PracticeProbe().verify(CommandLine.arguments[2])
        print("PASS setup: first launch, inherited completion, relaunch, reinstall, upgrade, resume, defer and Finder reopen")
    }
}
