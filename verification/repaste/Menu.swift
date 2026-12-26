import Foundation

// Apple NSPasteboard.clearContents and setString, reviewed 2026-12-26.
// No AppKit imports. Each run starts with an unrelated user copy.
@MainActor
final class NSPasteboard {
    enum Kind { case string }
    static let general = NSPasteboard()
    var value: String?
    var accept = true
    func clearContents() { value = nil }
    @discardableResult
    func setString(_ text: String, forType: Kind) -> Bool {
        if accept { value = text }
        return accept
    }
}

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
    var lastResult: String?
    var notices = [String]()
    var task: Task<Void, Never>?
    static var focused = 0
    static func frontmostContext() -> Int { focused }
    func showNotice(_ text: String, for seconds: Double, sound: String?) { notices.append(text) }

    /* paste */
    /* copy */

    static func main() async {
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
        for accept in [false, true] {
            for text in ["raw", "clean", "fix", "retry"] {
                let board = NSPasteboard.general
                board.value = "original"
                board.accept = accept
                copyToPasteboard(text)
                print(["copy", String(accept), text, board.value ?? "-"].joined(separator: "|"))
            }
        }
    }
}
