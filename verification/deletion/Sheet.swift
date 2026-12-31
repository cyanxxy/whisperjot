import Foundation

private enum MainSection: CaseIterable { case history, general, dictionary, about }

private final class Menu {
    var window: Menu? { self }
    var model: Menu { self }
    var NSApp: Menu { self }
    var selection = MainSection.history
    var attachedSheet: Menu?
    var isMiniaturized = false
    var visible = false
    var active = false
    func deminiaturize(_ sender: Any?) { isMiniaturized = false }
    func showWindow(_ sender: Any?) { visible = true }
    func activate() { active = true }
    /* show */

    static func check() {
        for requested in MainSection.allCases {
            for minimized in [false, true] {
                let menu = Menu()
                menu.isMiniaturized = minimized
                menu.attachedSheet = Menu()
                menu.show(section: requested)
                precondition(menu.visible && menu.active && !menu.isMiniaturized)
                precondition(menu.selection == .history)
                menu.attachedSheet = nil
                precondition(menu.selection == .history)
                menu.show(section: requested)
                precondition(menu.selection == requested)
            }
        }
    }
}

public struct DictationRecord: Equatable, Sendable {
    let id = "record"
    let folderURL = URL(fileURLWithPath: "/", isDirectory: true)
    var folder: String { folderURL.path }
    var rawTranscript: String? = "raw"
    var cleanedTranscript: String? = "old"
    var correctionID: UUID?
    var displayText: String { cleanedTranscript ?? rawTranscript ?? "" }
    /* comparison */
}

/* editor */

final class Target {
    var current = DictationRecord()
    var accepts = true
    var writes = 0
    var learned = [(String, String)]()
    var failures = 0
    var historyStore: Target? { self }
    var learning: Target { self }

    func saveCorrection(of record: DictationRecord, to text: String) -> HistoryCorrection {
        guard record.sameTranscript(as: current) else { return .conflict(current) }
        guard text != current.displayText else { return .unchanged(current) }
        writes += 1
        guard accepts else { return .writeFailed }
        current.correctionID = UUID()
        current.cleanedTranscript = text
        return .saved(current)
    }
    func learnFromFix(original: String, corrected: String) -> String? {
        learned.append((original, corrected))
        return nil
    }
    func showLearned(_ term: String) { preconditionFailure("Unexpected word") }
    func showNotice(_ message: String, for seconds: Double, sound: String?) { failures += 1 }

    lazy var correct: (DictationRecord, String, String) -> HistoryCorrection = /* callback */
}

@main
struct Sheet {
    var record = DictationRecord()
    var showRaw = false
    var editor = HistoryDraft()
    let target = Target()
    /* methods */

    func checkControls() {
        let deleteVisible = /* delete */
        let doneVisible = /* done */
        let dismissalBlocked = /* blocked */
        precondition(deleteVisible != editor.editing && doneVisible != editor.editing)
        precondition(dismissalBlocked == editor.editing)
    }

    mutating func begin() { editor.begin(on: shown); checkControls() }
    mutating func refresh() { record = target.current; /* Refresh */; checkControls() }
    mutating func save() { let onSave = target.correct; /* Save */; checkControls() }
    mutating func keep(_ latest: DictationRecord) { let onSave = target.correct; /* Keep */; checkControls() }
    mutating func restart(_ latest: DictationRecord) { /* Restart */; checkControls() }
    mutating func cancel() { /* Cancel */; checkControls() }

    static func main() {
        Menu.check()
        // Refresh at the user action boundary without relying on a run loop.
        for success in [true, false] {
            for replaced in [false, true] {
                for input in ["", "  ", "old", " old ", "  my fix  ", "retry"] {
                    var sheet = Sheet()
                    sheet.checkControls()
                    sheet.target.accepts = success
                    sheet.begin()
                    if replaced {
                        sheet.target.current.cleanedTranscript = "retry"
                        sheet.refresh()
                    }
                    let prior = sheet.shownText
                    sheet.editor.text = input
                    sheet.save()
                    if let current = sheet.editor.conflict {
                        precondition(sheet.target.writes == 0 && sheet.editor.text == input)
                        sheet.keep(current)
                    }
                    let expected = input.trimmingCharacters(in: .whitespacesAndNewlines)
                    let changed = !expected.isEmpty && expected != prior
                    let teaches = expected != "old"
                    precondition(sheet.target.writes == (changed ? 1 : 0))
                    precondition(sheet.target.learned.count == (changed && success && teaches ? 1 : 0))
                    precondition(sheet.target.failures == (changed && !success ? 1 : 0))
                    precondition(sheet.shownText == (changed && success ? expected : prior))
                    precondition(sheet.editor.editing == (changed && !success))
                    if sheet.editor.editing {
                        precondition(sheet.editor.text == input)
                        var retry = sheet
                        retry.target.accepts = true
                        if let current = retry.editor.conflict { retry.keep(current) } else { retry.save() }
                        precondition(!retry.editor.editing && retry.shownText == expected)
                        precondition(retry.target.learned.count == (teaches ? 1 : 0))
                        sheet.cancel()
                    }
                    let shown = sheet.shownText
                    sheet.begin()
                    precondition(sheet.editor.text == shown)
                    if input == "  my fix  " && !replaced {
                        print([success ? "saved" : "refused", shown, sheet.editor.text].joined(separator: "|"))
                    }
                }
            }
        }

        // Two answers arrive before the first pane refresh. Confirming the
        // first one cannot authorize replacing the second.
        var sheet = Sheet()
        sheet.begin()
        sheet.editor.text = "mine"
        sheet.target.current.cleanedTranscript = "one"
        sheet.save()
        guard let first = sheet.editor.conflict else { preconditionFailure("Missed the first replacement") }
        sheet.target.current.cleanedTranscript = "two"
        sheet.keep(first)
        guard let second = sheet.editor.conflict else { preconditionFailure("Missed the second replacement") }
        precondition(sheet.target.learned.isEmpty && sheet.target.failures == 0 && sheet.editor.text == "mine")
        sheet.keep(first)
        precondition(sheet.target.writes == 0 && sheet.editor.editing)
        sheet.keep(second)
        precondition(sheet.target.learned.count == 1 && sheet.target.learned[0] == ("old", "mine"))
        sheet.begin()
        precondition(sheet.editor.text == "mine")
        sheet.editor.text = "second fix"
        sheet.refresh()
        precondition(sheet.editor.conflict == nil && sheet.editor.text == "second fix")
        sheet.save()
        precondition(sheet.target.learned[1] == ("mine", "second fix"))
        sheet.begin()
        sheet.editor.text = "draft"
        sheet.target.current.rawTranscript = "different raw"
        sheet.refresh()
        guard let latest = sheet.editor.conflict else { preconditionFailure("Raw-only change was missed") }
        sheet.restart(latest)
        precondition(sheet.editor.text == "second fix" && sheet.editor.conflict == nil)
        sheet.editor.text = "identical"
        sheet.target.current.cleanedTranscript = "identical"
        sheet.save()
        guard let equal = sheet.editor.conflict else { preconditionFailure("Missing conflict before refresh") }
        sheet.keep(equal)
        precondition(sheet.target.learned.count == 2 && !sheet.editor.editing)
        sheet.begin()
        sheet.editor.text = "same"
        sheet.target.current.cleanedTranscript = "same"
        sheet.refresh()
        guard let matching = sheet.editor.conflict else { preconditionFailure("Missing matching conflict") }
        sheet.target.current.cleanedTranscript = "arrived after refresh"
        sheet.keep(matching)
        precondition(sheet.editor.text == "same" && sheet.editor.conflict?.displayText == "arrived after refresh")
        precondition(sheet.target.learned.count == 2 && sheet.target.writes == 2)
    }
}
