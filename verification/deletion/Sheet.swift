import Foundation

struct Row {
    var rawTranscript: String? = "raw"
    var cleanedTranscript: String? = "old"
    var displayText: String { cleanedTranscript ?? rawTranscript ?? "" }
}

final class Target {
    var accepts = false
    var writes = 0
    var learned = 0
    var failures = 0
    var historyStore: Target? { self }
    var learning: Target { self }
    func updateTranscript(of record: Row, to text: String) -> Bool {
        writes += 1
        return accepts
    }
    func learnFromFix(original: String, corrected: String) -> String? {
        precondition(original == "old" && ["my fix", "retry"].contains(corrected))
        learned += 1
        return nil
    }
    func showLearned(_ term: String) { preconditionFailure("Unexpected word") }
    func showNotice(_ message: String, for seconds: Double, sound: String?) { failures += 1 }

    lazy var correct: (Row, String, String) -> Bool = /* callback */
}

@main
struct Sheet {
    var record = Row()
    var editing = false
    var showRaw = false
    var draft = ""
    var draftBase = ""
    var savedText: String?
    let target = Target()

    mutating func onSave(_ original: String, _ fixed: String) -> Bool {
        target.correct(record, original, fixed)
    }

    mutating func refresh(_ text: String) {
        record.cleanedTranscript = text
        /* refresh */
    }

    /* methods */

    mutating func save() {
        /* action */
    }

    static func main() {
        // SwiftUI State, Apple, 2026-12-28. Drive Save before the pane's
        // debounced refresh, then deliver that refresh explicitly.
        for success in [true, false] {
            for replaced in [false, true] {
                for input in ["", "  ", "old", " old ", "  my fix  ", "retry"] {
                    var sheet = Sheet()
                    sheet.target.accepts = success
                    sheet.startEditing()
                    if replaced { sheet.refresh("retry") }
                    let prior = sheet.shownText
                    sheet.draft = input
                    sheet.save()
                    let changed = input == "  my fix  " || (input == "retry" && !replaced)
                    let expected = input == "retry" ? "retry" : "my fix"
                    precondition(sheet.target.writes == (changed ? 1 : 0))
                    precondition(sheet.target.learned == (changed && success ? 1 : 0))
                    precondition(sheet.target.failures == (changed && !success ? 1 : 0))
                    precondition(sheet.shownText == (changed && success ? expected : prior))
                    precondition(sheet.editing == (changed && !success))
                    if sheet.editing {
                        precondition(sheet.draft == input)
                        var retry = sheet
                        retry.target.accepts = true
                        retry.save()
                        precondition(!retry.editing && retry.shownText == expected && retry.target.learned == 1)
                        sheet.editing = false // cancel the retained draft
                    }
                    let shown = sheet.shownText
                    sheet.startEditing()
                    precondition(sheet.draft == shown)
                    if input == "  my fix  " && !replaced {
                        print([success ? "saved" : "refused", shown, sheet.draft].joined(separator: "|"))
                    }
                    sheet.refresh("newer")
                    precondition(sheet.shownText == "newer")
                }
            }
        }
    }
}
