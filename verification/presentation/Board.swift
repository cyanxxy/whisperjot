// Apple NSPasteboard.writeObjects and clearContents, checked 2026-12-26.
// Replace the system calls with a deterministic acceptance decision.
// These types never import AppKit or use an actual pasteboard.
enum PasteInserter {
    enum Format { case string }
    typealias ItemData = [Format: Data]
}

@MainActor
final class PromisedText {
    init(_ text: String, onRead: @escaping @MainActor () -> Void) {}
}

final class NSPasteboardItem {
    func setData(_ data: Data, forType: PasteInserter.Format) {}
    func setDataProvider(_ promise: PromisedText, forTypes: [PasteInserter.Format]) -> Bool { true }
    func setString(_ text: String, forType: PasteInserter.Format) {}
}

enum Log {
    struct Sink { func error(_ text: String) {} }
    static let insertion = Sink()
}

@MainActor
final class SystemProbe {
    var changeCount = 1
    var items = 1
    var writes = 0
    var accepted = false
    private var promise: PromisedText?
    private var pasteboard: SystemProbe { self }

    func clearContents() {
        changeCount += 1
        items = 0
    }

    @discardableResult
    func writeObjects(_ proposed: [NSPasteboardItem]) -> Bool {
        writes += 1
        if accepted {
            changeCount += 1
            items = proposed.count
        }
        return accepted
    }

    /* writes */

    static func check() {
        for accept in [false, true] {
            for delayed in [false, true] {
                let board = SystemProbe()
                board.accepted = accept
                let promise: Bool
                if delayed {
                    promise = board.replaceContents(with: [:], promising: "words", onRead: {})
                } else {
                    board.replaceContents(with: [[.string: Data("words".utf8)]], ifUnchangedSince: nil)
                    promise = false
                }
                print("board", accept, delayed, promise, board.items, board.writes, separator: "|")
            }
        }
    }
}
