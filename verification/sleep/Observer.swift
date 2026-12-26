// NSWorkspace notifications, Apple, checked 2026-12-26.
// Capture calls in the actual observer closures without putting the Mac to sleep.
@MainActor
final class Observer {
    enum Phase { case idle, warming, recording(locked: Bool), finalizing, transcribing, inserting }
    var coordinator: Observer { self }
    var state: Phase = .idle
    var actions = [String]()

    func prepareForSleep() { actions.append("sleep") }
    func didWake() { actions.append("wake") }

    func deliver() {
        let sleep: (Int) -> Void = /* willSleep */
        sleep(0)
    }

    func resume() {
        let wake: (Int) -> Void = /* didWake */
        wake(0)
    }
}

@main
struct Driver {
    @MainActor static func main() async {
        let cases: [(String, Observer.Phase)] = [
            ("idle", .idle), ("warming", .warming), ("held", .recording(locked: false)),
            ("locked", .recording(locked: true)), ("finalizing", .finalizing),
            ("transcribing", .transcribing), ("inserting", .inserting),
        ]
        for (start, initial) in cases {
            for (end, current) in cases {
                let observer = Observer()
                observer.state = initial
                observer.deliver()
                let actions = observer.actions
                observer.state = current
                observer.resume()
                precondition(observer.actions == ["sleep", "wake"])
                print(start, end, actions.isEmpty ? "none" : actions.joined(separator: ","))
            }
        }
    }
}
