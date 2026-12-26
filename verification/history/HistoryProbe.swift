// The presenter sees the same four provider classes as the queue tests.
// Bind file access to the supplied row, with no system preferences or UI.
struct DictationRecord {
    let status: String
    let errorCode: String?
    let rawTranscript: String?
    let audio: Bool
    let provider: String?
    var folderURL: Self { self }
    var displayText: String { rawTranscript ?? "" }
    var isPartial: Bool { rawTranscript != nil && errorCode == "partial" }
}

struct SessionMeta {
    /* status */
    static func read(from row: DictationRecord) -> DictationRecord? { row }
}

struct SettingsStore {
    enum TranscriptionProvider: String {
        case gemini, openAI
        var displayName: String { self == .gemini ? "Gemini" : "OpenAI" }
    }
    let transcriptionProvider = TranscriptionProvider.gemini
}

@main
struct HistoryPane {
    func audioExists(_ record: DictationRecord) -> Bool { record.audio }
    /* methods */

    private func describe(_ record: DictationRecord) {
        let attention = Self.needsAttention(record)
        let retry = attention ? (/* attention guard */) : true
        let title = attention ? attentionTitle(record) : "timeline"
        let detail = Self.statusDisplayName(record)
        print([record.status, record.errorCode ?? "-", record.provider ?? "-",
               record.audio ? "audio" : "gone", retry ? "retry" : "hidden",
               "detail-retry", title, detail].joined(separator: "|"))
    }

    static func main() {
        let pane = Self()
        for status in ["inserted", "copiedToClipboard", "awaitingChip", "heldSecure", "recovered", "failed"] {
            for audio in [false, true] {
                pane.describe(DictationRecord(status: status, errorCode: nil, rawTranscript: status == "failed" ? nil : "old",
                                              audio: audio, provider: nil))
            }
        }
        for code in ["offline", "recovered"] {
            for service in [nil, "gemini", "openAI", "future"] {
                pane.describe(DictationRecord(status: "queuedForRetry", errorCode: code, rawTranscript: nil,
                                              audio: true, provider: service))
            }
        }
    }
}
