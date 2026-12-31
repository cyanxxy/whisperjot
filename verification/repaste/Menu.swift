import Foundation

/* system board */

// Compile the production Copy command and both write paths. No system
// pasteboard, event tap, keyboard shortcut registration or posting.
@MainActor
final class HistoryCopy {
    typealias ItemData = PasteInserter.ItemData
    static let transientType = PasteInserter.Format.transient
    let pasteboard = SystemProbe()
    var pending: (snapshot: [ItemData], changeCount: Int)?
    func cancelPendingWork() {}
    func userClipboard(at revision: Int) -> [ItemData] {
        pasteboard.value.map { [[.string: Data($0.utf8)]] } ?? []
    }

    /* copy */
}

typealias DictationContext = Int
typealias InsertionOutcome = Outcome
enum Outcome: String, CaseIterable {
    case inserted, frontmostChanged, fellBackToClipboard, blockedSecureField
}

@MainActor
struct InsertionCoordinator {
    static var next = Outcome.inserted
    static var calls = [(String, Int, Bool)]()
    func insert(_ text: String, context: Int, allowSubmit: Bool) async -> Outcome {
        Self.calls.append((text, context, allowSubmit))
        return Self.next
    }
}

@main
@MainActor
final class Menu {
    var coordinator: Menu { self }
    let insertion = InsertionCoordinator()
    var canStartWork = true
    var deliveryGeneration = 0
    struct State { var isAtRest = true }
    let state = State()
    /* manual */
    var lastResult: String?
    var notices = [String]()
    var task: Task<Void, Never>?
    static var focused = 0
    static func frontmostContext() -> Int { focused }
    func showNotice(_ text: String, for seconds: Double, sound: String?) { notices.append(text) }

    /* paste */

    static func main() async {
        for alreadyAsleep in [false, true] {
            let menu = Menu()
            menu.lastResult = "private"
            menu.canStartWork = !alreadyAsleep
            menu.pasteLastTranscript()
            if !alreadyAsleep { menu.deliveryGeneration += 1 }
            menu.canStartWork = true
            await menu.task?.value
            precondition(InsertionCoordinator.calls.isEmpty)
        }
        for word: String? in [nil, "clean", "fix", "retry", "new"] {
            for outcome in Outcome.allCases {
                let menu = Menu()
                menu.lastResult = word
                focused = 41
                InsertionCoordinator.calls = []
                InsertionCoordinator.next = outcome
                menu.pasteLastTranscript()
                // No suspension before this change. Context is sampled by
                // the scheduled operation, after the menu action returns.
                focused = 42
                await menu.task?.value
                let calls = InsertionCoordinator.calls
                precondition(calls.count == (word == nil ? 0 : 1))
                if let first = calls.first { precondition(first.1 == 42) }
                print([word ?? "-", outcome.rawValue, calls.first?.0 ?? "-",
                       String(calls.first?.2 ?? false), menu.notices.first ?? "-"].joined(separator: "|"))
            }
        }
        let interrupted = HistoryCopy()
        interrupted.pasteboard.competeOnRefusal = true
        precondition(!interrupted.copyOnly("words"))
        precondition(interrupted.pasteboard.value == "newer" && interrupted.pasteboard.writes == 1)
        for accept in [false, true] {
            for text in ["raw", "clean", "fix", "retry"] {
                let copy = HistoryCopy()
                let board = copy.pasteboard
                board.accepted = accept
                precondition(copy.copyOnly(text) == accept)
                precondition(board.writes == (accept ? 1 : 2))
                print(["copy", String(accept), text, board.value ?? "-"].joined(separator: "|"))
            }
        }
    }
}
