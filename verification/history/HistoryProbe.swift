import Foundation

// The presenter sees the same four provider classes as the queue tests.
// Bind file access to the supplied row, with no system preferences or UI.
struct DictationRecord {
    let status: String
    let errorCode: String?
    let rawTranscript: String?
    var cleanedTranscript: String?
    let audio: Bool
    let provider: String?
    var requestedModel: String?
    var retryNotBefore: Date?
    var changedEndpoint = false
    func matchesSelection(_ service: SettingsStore.TranscriptionProvider) -> Bool {
        (provider == nil || provider == service.rawValue) && requestedModel == nil && !changedEndpoint
    }
    var folderURL: Self { self }
    var displayText: String { rawTranscript ?? "" }
    var isPartial: Bool { rawTranscript != nil && errorCode == "partial" }
    /* attention predicate */
}

enum HistoryStore { /* codes */ }

struct SessionMeta {
    /* status */
    static func read(from row: DictationRecord) -> DictationRecord? { row }
}

struct SettingsStore {
    enum TranscriptionProvider: String {
        case gemini, openAI, tinyASR
        var displayName: String { self == .gemini ? "Gemini" : "OpenAI" }
    }
    let revision = 0
    static func chosenProvider() -> TranscriptionProvider? { .gemini }
    func isProviderReady(_ provider: TranscriptionProvider) -> Bool { provider != .tinyASR }
}

enum ObservableSettings { static let shared = SettingsStore() }

enum FileLayout {
    static func hasAudio(in record: DictationRecord) -> Bool { record.audio }
}

@main
struct HistoryPane {
    /* methods */

    private func describe(_ record: DictationRecord) {
        let attention = record.needsAttention
        let retry = attention ? (/* attention guard */) : (/* timeline guard */)
        let title = attention ? Self.attentionTitle(record) : "timeline"
        let detail = Self.statusDisplayName(record)
        print([record.status, record.errorCode ?? "-", record.provider ?? "-",
               record.audio ? "audio" : "gone", retry ? "retry" : "hidden",
               (/* detail guard */) ? "detail-retry" : "hidden", title, detail].joined(separator: "|"))
    }

    static func main() {
        let pane = Self()
        let waiting = DictationRecord(status: "queuedForRetry", errorCode: "offline", rawTranscript: nil,
                                      audio: true, provider: "gemini", requestedModel: "previous")
        precondition(Self.attentionTitle(waiting).contains("Waiting for previous"))
        let deferred = DictationRecord(status: "failed", errorCode: "retry_after", rawTranscript: nil,
                                       audio: true, provider: "gemini", retryNotBefore: .distantFuture)
        precondition(Self.attentionTitle(deferred).contains("Retry eligible"))
        let account = DictationRecord(status: "failed", errorCode: "account_action", rawTranscript: nil,
                                      audio: true, provider: "gemini")
        precondition(Self.attentionTitle(account).contains("account access"))
        for code in ["auth", "quota", "retry_after", "timeout", "network", "rate_limit", "model"] {
            let mismatch = DictationRecord(status: "failed", errorCode: code, rawTranscript: nil,
                                            audio: true, provider: "gemini", changedEndpoint: true)
            precondition(Self.attentionTitle(mismatch).contains("Waiting for original endpoint"))
            precondition(Self.statusDisplayName(mismatch) == Self.attentionTitle(mismatch))
        }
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
