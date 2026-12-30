import Foundation

// An AppKit-free launch record. Each visible PID comes from the model.
// NSRunningApplication.runningApplications(withBundleIdentifier:),
// Apple reference reviewed 2026-12-26.
struct Process {
    let processIdentifier: Int
    var isFinishedLaunching = false
}

@MainActor
enum FileLayout {
    static var occupied = false
    static func acquireInstanceLock() throws -> Bool? { occupied ? nil : true }
}

@MainActor
final class Controller {
    enum Event: String { case finalize, cancel }
    var coordinator: Controller { self }
    var commands: [String] = []
    func handle(_ event: Event) { commands.append(event.rawValue) }
    func openSettings(section: String?) { commands.append(section ?? "settings") }
    func openHistory() { commands.append("history") }
    func openDictionary() { commands.append("dictionary") }
    func presentOnboarding(resuming: Bool) { commands.append("onboarding") }
    func startHandsFree() { commands.append("start") }
    func toggleHandsFree() { commands.append("toggle") }
}

@MainActor
final class Launch {
    private var instanceLock: Bool?
    private var dictationController: Controller?
    var calls: [String] = []
    private var queue: [@MainActor () -> Void] = []
    private func enqueue(_ operation: @escaping @MainActor () -> Void) { queue.append(operation) }
    func deliver() {
        for action in queue { action() }
        queue.removeAll()
    }
    private func registerURLHandler() { calls.append("register") }
    func willLaunch(pid: Int, visible: [Process]) {
        /* admission */
    }
    func ready(_ controller: Controller) {
        dictationController = controller
        /* replay */
    }
    /* links */
}

@main
struct Check {
    @MainActor
    static func main() {
        for mask in 1...7 {
            let peers = (0..<3).filter { mask & (1 << $0) != 0 }.map { Process(processIdentifier: $0) }
            for item in peers {
                for occupied in [false, true] {
                    FileLayout.occupied = occupied
                    let app = Launch()
                    app.willLaunch(pid: item.processIdentifier, visible: peers)
                    let expected = occupied ? ["exit"] : ["register", "identity", "format"]
                    if app.calls != expected {
                        print("FAIL Mac launch decision: \(mask) \(item.processIdentifier) \(app.calls)")
                        exit(1)
                    }
                    print("decision \(mask) \(item.processIdentifier) \(occupied ? 1 : 0) \(app.calls[0])")
                }
                if peers.count > 1 {
                    FileLayout.occupied = false
                    let app = Launch()
                    app.willLaunch(pid: item.processIdentifier, visible: peers.map {
                        Process(processIdentifier: $0.processIdentifier, isFinishedLaunching: true)
                    })
                    precondition(app.calls == ["exit"], "a running older build must keep ownership")
                }
            }
        }
        let links = [
            ("history", "history"), ("dictionary", "dictionary"), ("settings", "settings"),
            ("settings/privacy", "privacy"), ("onboarding", "onboarding"), ("start-hands-free", "start"),
            ("toggle", "toggle"), ("stop", "finalize"), ("cancel", "cancel"), ("unknown", "")
        ]
        var total = 0
        for a in links {
            for b in links {
                let pair = [a, b]
                for split in 0...2 {
                    let app = Launch()
                    let controller = Controller()
                    for (link, _) in pair.prefix(split) { app.receive("fixture://" + link) }
                    app.deliver()
                    precondition(controller.commands.isEmpty)
                    app.ready(controller)
                    for (link, _) in pair.dropFirst(split) { app.receive("fixture://" + link) }
                    app.deliver()
                    let expected = pair.map { $0.1 }.filter { !$0.isEmpty }
                    precondition(controller.commands == expected, "\(pair) \(split) \(controller.commands)")
                    total += 1
                }
            }
        }
        print("PASS Mac delivery: \(total) cold/warm URL pairs")
    }
}
