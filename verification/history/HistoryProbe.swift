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

enum ObservableSettings { static let shared = SettingsStore() }

enum FileLayout {
    static func hasAudio(in record: DictationRecord) -> Bool { record.audio }
}

@main
struct HistoryPane {
    /* methods */

    private func describe(_ record: DictationRecord) {
        let attention = Self.needsAttention(record)
        let retry = attention ? (/* attention guard */) : (/* timeline guard */)
        let title = attention ? Self.attentionTitle(record) : "timeline"
        let detail = Self.statusDisplayName(record)
        print([record.status, record.errorCode ?? "-", record.provider ?? "-",
               record.audio ? "audio" : "gone", retry ? "retry" : "hidden",
               (/* detail guard */) ? "detail-retry" : "hidden", title, detail].joined(separator: "|"))
    }

    static func main() {
        let pane = Self()
        for status in ["inserted", "copiedToClipboard", "awaitingChip", "heldSecure", "recovered", "failed"] {
            for audio in [false, true] {
                pane.describe(DictationRecord(status: status, errorCode: nil, rawTranscript: status == "failed" ? nil : "old",
                                              audio: audio, provider: nil))
            }
        }
        pane.describe(DictationRecord(status: "failed", errorCode: "empty", rawTranscript: "old",
                                      audio: false, provider: nil))
        pane.describe(DictationRecord(status: "queuedForRetry", errorCode: "offline", rawTranscript: nil,
                                      audio: false, provider: "gemini"))
        for code in ["offline", "recovered"] {
            for service in [nil, "gemini", "openAI", "future"] {
                pane.describe(DictationRecord(status: "queuedForRetry", errorCode: code, rawTranscript: nil,
                                              audio: true, provider: service))
            }
        }
    }
}
