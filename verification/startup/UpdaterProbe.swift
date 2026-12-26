// Compile AppUpdater.swift unchanged against a recording Sparkle stand-in.
// Shadow NSApp so a manual check never activates a window.
import Foundation
import JotCore
import Sparkle

@MainActor final class Application {
    private(set) var activations = 0
    func activate() { activations += 1 }
}
@MainActor let NSApp = Application()

@main
enum UpdaterProbe {
    @MainActor static func main() {
        typealias Spy = SPUStandardUpdaterController
        let expected = CommandLine.arguments[1] == "enabled"
        let initial = CommandLine.arguments[2]
        Spy.savedChoice = initial == "none" ? nil : initial == "on"
        let original = Spy.savedChoice
        let updater = AppUpdater.shared
        precondition((updater != nil) == expected, "Updater availability does not match the bundle")
        precondition(Spy.instances == 0, "Controller created before startup")
        updater?.start()
        precondition(Spy.instances == (expected ? 1 : 0) && Spy.instances == Spy.starts)
        precondition(Spy.manualChecks == 0 && Spy.savedChoice == original)
        guard let updater else { return }
        precondition(updater.canCheck && updater.supportsGentleScheduledUpdateReminders)
        precondition(updater.checksOnSchedule == (initial == "on"))

        // Reach both waiting states under both schedule settings, then
        // exercise all driver callbacks and the independent manual check.
        let item = SUAppcastItem()
        for enabled in [false, true] {
            updater.checksOnSchedule = enabled
            precondition(Spy.savedChoice == enabled)
            for waiting in [false, true] {
                for action in ["scheduled", "manual", "attention", "finished", "check"] {
                    updater.standardUserDriverWillFinishUpdateSession()
                    if waiting {
                        updater.standardUserDriverWillHandleShowingUpdate(
                            true, forUpdate: item, state: .init(userInitiated: false))
                    }
                    precondition(updater.updateIsWaiting == waiting)
                    let before = Spy.manualChecks
                    switch action {
                    case "scheduled", "manual":
                        updater.standardUserDriverWillHandleShowingUpdate(
                            true, forUpdate: item, state: .init(userInitiated: action == "manual"))
                    case "attention": updater.standardUserDriverDidReceiveUserAttention(forUpdate: item)
                    case "finished": updater.standardUserDriverWillFinishUpdateSession()
                    default: updater.checkNow()
                    }
                    let shouldWait = action == "scheduled" || (waiting && (action == "check" || action == "manual"))
                    precondition(updater.updateIsWaiting == shouldWait, "Wrong reminder after \(action)")
                    precondition(Spy.manualChecks == before + (action == "check" ? 1 : 0))
                    precondition(NSApp.activations == Spy.manualChecks)
                    precondition(Spy.savedChoice == enabled && updater.checksOnSchedule == enabled)
                }
            }
        }
    }
}
