// Compile the app's release launch and reopen decisions against a temporary
// bundle directory and isolated preferences. No access to TCC or Keychain.
import Foundation

public enum HotkeyKey { case fn, rightOption }

public enum AccessibilityTrust {
    public enum Grant { case none, someApps, allApps }
    static var isTrusted = true
}

struct SettingsStore {
    static var completed = true
    var hasCompletedOnboarding: Bool { Self.completed }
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
    private func activateEngine() { active = true }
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
        print("PASS setup: first launch, inherited completion, relaunch, reinstall, upgrade, resume, defer and Finder reopen")
    }
}
