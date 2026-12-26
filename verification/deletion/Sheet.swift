import Foundation

struct Row {
    var rawTranscript: String? = "raw"
    var cleanedTranscript: String? = "old"
    var displayText: String { cleanedTranscript ?? rawTranscript ?? "" }
}

@main
struct Sheet {
    var record = Row()
    var editing = false
    var showRaw = false
    var draft = ""
    var draftBase = ""
    var savedText: String?
    var attempts = 0
    var persist = false

    mutating func onSave(_ original: String, _ fixed: String) {
        precondition(original == "old" && fixed == "my fix")
        attempts += 1
        if persist {
            record.cleanedTranscript = fixed
            /* refresh */
        }
    }

    /* methods */

    mutating func save() {
        /* action */
    }

    static func main() {
        for success in [true, false] {
            var sheet = Sheet(persist: success)
            sheet.startEditing()
            sheet.draft = "  my fix  "
            sheet.save()
            precondition(!sheet.editing && sheet.attempts == 1)
            let shown = sheet.shownText
            sheet.startEditing()
            print([success ? "saved" : "refused", shown, sheet.draft].joined(separator: "|"))
        }
        for draft in ["", "  ", "old", " old "] {
            var sheet = Sheet()
            sheet.startEditing()
            sheet.draft = draft
            sheet.save()
            precondition(sheet.attempts == 0 && sheet.shownText == "old")
        }
    }
}
