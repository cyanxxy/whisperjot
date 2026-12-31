// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import AppKit
import AVFoundation
import JotCore
import Observation
import SwiftUI

/// The History pane of the main window: proof that nothing is ever lost.
/// Stats up top, day-grouped searchable list, row → detail sheet with
/// Cleaned/Raw, audio playback, retry, delete, and fixing the text.
struct HistoryPane: View {
    let store: HistoryStore
    let onRetry: (DictationRecord) -> Void
    /// Saves the user's fix and learns the words they corrected, against the
    /// text the edit started from.
    let onCorrect: (DictationRecord, _ original: String, _ fixed: String) -> HistoryCorrection
    let activeSessionFolder: () -> URL?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var query = ""
    @State private var records: [DictationRecord] = []
    @State private var stats = HistoryStore.Stats(totalWords: 0, totalDictations: 0, averageWPM: 0)
    @State private var detailRecord: DictationRecord?
    @State private var showAllAttention = false
    @State private var discardSelection: [DictationRecord]?
    @State private var discardReport: HistoryDiscard?
    @State private var deletionFailed = false
    @State private var copyFailed = false
    private let settings = ObservableSettings.shared

    var body: some View {
        VStack(spacing: 0) {
            header
            if copyFailed {
                CaptionText("Couldn’t copy. Open the dictation and select the text to copy it.", isError: true)
            }
            if deletionFailed {
                Text("Couldn't delete everything you selected. Try again.")
                    .jotFont(.labelSmall)
            }
            if let report = discardReport {
                if report.skipped > 0 {
                    CaptionText(report.skipped == 1
                        ? "Skipped a recording that changed or became unavailable."
                        : "Skipped \(report.skipped) changed or unavailable recordings.")
                }
                if report.failed > 0 {
                    CaptionText(report.failed == 1
                        ? "Couldn’t remove one recording. Try again."
                        : "Couldn’t remove \(report.failed) recordings. Try again.", isError: true)
                }
            }
            if records.isEmpty {
                emptyState
            } else {
                recordList
            }
        }
        .onAppear(perform: reload)
        // Live pane: dictations landing, retries draining, and deletions all
        // announce themselves — no polling, no guessed delays.
        .onReceive(
            NotificationCenter.default.publisher(for: .gtHistoryDidChange)
                .debounce(for: .milliseconds(250), scheduler: RunLoop.main)
        ) { _ in
            // Background changes (a dictation landing, a retry draining)
            // animate in; search keystrokes below reload without animation.
            withAnimation(reduceMotion ? nil : JotMotion.defaultEffects) { reload() }
        }
        // SwiftUI confirmationDialog(presenting:) and Binding, checked
        // 2026-12-31. The shelf can disappear while the user is deciding.
        .confirmationDialog("Discard the selected recordings?", isPresented: Binding(
            get: { discardSelection != nil },
            set: { if !$0 { discardSelection = nil } }
        ), presenting: discardSelection) { selected in
            Button(selected.count == 1 ? "Discard Recording" : "Discard \(selected.count) Recordings", role: .destructive) {
                discardReport = store.discardAttention(selected, sparing: activeSessionFolder())
                reload()
            }
        } message: { _ in
            Text("This deletes the selected recordings and their audio. Changed recordings will be skipped.")
        }
        .sheet(item: $detailRecord) { record in
            RecordDetailSheet(
                record: record,
                onRetry: { onRetry(record) },
                onSave: onCorrect,
                onDelete: {
                    delete([record])
                    detailRecord = nil
                    reload()
                }
            )
        }
    }

    // MARK: - Header (stats + search)

    private var header: some View {
        VStack(spacing: JotUI.Spacing.s) {
            HStack(spacing: JotUI.Spacing.xl) {
                stat(value: "\(stats.totalWords)", label: "words dictated")
                stat(value: "\(stats.totalDictations)", label: "dictations")
                stat(value: stats.averageWPM > 0 ? "\(stats.averageWPM)" : "—", label: "avg WPM")
                Spacer()
                HStack(spacing: 3) {
                    ForEach(0..<4, id: \.self) { index in
                        Capsule().fill(JotUI.Colors.brandQuad[index])
                            .frame(width: 12, height: 4)
                    }
                }
            }
            HStack(spacing: JotUI.Spacing.xs) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search your dictations", text: $query)
                    .textFieldStyle(.plain)
                    .jotFont(.body)
                    .onChange(of: query) { _, _ in reloadRecords() }
            }
            .padding(.horizontal, JotUI.Spacing.s)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: JotUI.Radius.small).fill(.quaternary.opacity(0.5)))
        }
        .padding(.horizontal, JotUI.Spacing.l)
        .padding(.top, JotUI.Spacing.l)
        .padding(.bottom, JotUI.Spacing.s)
    }

    private func stat(value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value)
                .jotFont(.title)
                .monospacedDigit()
                // SwiftUI ContentTransition.identity, checked 2026-12-30.
                .contentTransition(reduceMotion ? .identity : .numericText())
            Text(label)
                .jotFont(.labelSmall)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - List

    @MainActor
    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    private var groupedTimeline: [(day: String, items: [DictationRecord])] {
        var groups: [(String, [DictationRecord])] = []
        for record in timeline {
            let day = Self.dayFormatter.string(from: record.startedAt)
            if groups.last?.0 == day {
                groups[groups.count - 1].1.append(record)
            } else {
                groups.append((day, [record]))
            }
        }
        return groups.map { (day: $0.0, items: $0.1) }
    }

    /// Rows needing action (retryable) — pinned above the timeline of words.
    private var attention: [DictationRecord] { records.filter(\.needsAttention) }

    private var timeline: [DictationRecord] { records.filter { !$0.needsAttention } }

    private var recordList: some View {
        List {
            if !attention.isEmpty {
                Section {
                    // Capped shelf: attention must never bury the timeline of words.
                    ForEach(showAllAttention ? attention : Array(attention.prefix(3)), id: \.id) { record in
                        attentionRow(record)
                    }
                    if attention.count > 3 {
                        Button(showAllAttention ? "Show less" : "Show \(attention.count - 3) more") {
                            showAllAttention.toggle()
                        }
                        .buttonStyle(.link)
                        .jotFont(.labelSmall)
                    }
                } header: {
                    HStack(spacing: JotUI.Spacing.xxs) {
                        Circle().fill(JotUI.Colors.gYellow).frame(width: 6, height: 6)
                        Text("Needs attention (\(attention.count))")
                            .jotFont(.labelSmall)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Discard All") {
                            discardReport = nil
                            deletionFailed = false
                            discardSelection = attention
                        }
                        .buttonStyle(.link)
                        .jotFont(.labelSmall)
                    }
                }
            }
            ForEach(groupedTimeline, id: \.day) { group in
                Section {
                    ForEach(group.items, id: \.id) { record in
                        row(record)
                    }
                } header: {
                    Text(group.day)
                        .jotFont(.labelSmall)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
    }

    private func attentionRow(_ record: DictationRecord) -> some View {
        HStack(spacing: JotUI.Spacing.s) {
            Button {
                detailRecord = record
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(Self.attentionTitle(record))
                        .jotFont(.body)
                        .foregroundStyle(.primary)
                    if let message = record.errorMessage, !message.isEmpty {
                        Text(message)
                            .jotFont(.labelSmall)
                            .foregroundStyle(JotUI.Colors.error)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    HStack(spacing: JotUI.Spacing.xs) {
                        if let app = record.targetAppName { Text(app) }
                        if let duration = record.durationSeconds {
                            Text(String(format: "%.0fs of audio", duration))
                        }
                        Text(record.startedAt.formatted(date: .abbreviated, time: .shortened))
                    }
                    .jotFont(.labelSmall)
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open details and audio")
            if FileLayout.hasAudio(in: record.folderURL) {
                Button("Retry") {
                    onRetry(record)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            Button {
                delete([record])
                reload()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Discard this recording")
        }
        .padding(.vertical, 3)
    }

    /// Failed, and still picked up by the retry queue when its wall lifts.
    private static func retriesItself(_ code: String?) -> Bool {
        code == "auth" || code == "quota" || code == "retry_after" || code == "model" ||
            HistoryStore.transientErrorCodes.contains(code ?? "")
    }

    private static func waitingTitle(_ record: DictationRecord, detail: Bool) -> String {
        guard let meta = SessionMeta.read(from: record.folderURL) else { return "Recording details unavailable" }
        let _ = ObservableSettings.shared.revision
        guard let current = SettingsStore.chosenProvider() else { return "Choose a service in Settings → Transcription" }
        // SessionMeta.mayGo permits a missing legacy ID, but never an unknown one.
        if let id = meta.provider, id != current.rawValue {
            guard let service = SettingsStore.TranscriptionProvider(rawValue: id) else {
                return "Original service unavailable — Retry to use \(current.displayName)"
            }
            return "Waiting for \(service.displayName) — Retry to use \(current.displayName)"
        }
        if !meta.matchesSelection(current) {
            let target = meta.requestedModel ?? "original endpoint"
            return "Waiting for \(target) — Retry to use the current selection"
        }
        if current == .tinyASR && !SettingsStore().isProviderReady(.tinyASR) {
            return "Waiting for the TinyASR pack — check Settings → Transcription"
        }
        if let earliest = meta.retryNotBefore {
            return "Retry eligible from \(earliest.formatted(date: .abbreviated, time: .standard))"
        }
        return switch record.errorCode {
        case "auth": "API key was rejected — retries once you fix it in Settings → Transcription"
        case "quota": "Daily quota reached — retries automatically tomorrow"
        case "model": "Model not available — see Settings → Transcription"
        case "local_model": "On-device transcription failed — check Settings → Transcription"
        case "local_busy": "Local model busy — try again in History"
        case "rate_limit": "Rate limit reached — try again later"
        case "timeout": "Transcription timed out — try again"
        case "network": "Couldn’t reach the service — try again"
        default: detail ? "Queued — retries automatically" : "Waiting for network"
        }
    }

    private static func attentionTitle(_ record: DictationRecord, detail: Bool = false) -> String {
        let status = SessionMeta.Status(rawValue: record.status)
        if status == .cancelled {
            return FileLayout.hasAudio(in: record.folderURL) ? "Cancelled recording — audio kept" : "Cancelled recording — audio unavailable"
        }
        guard FileLayout.hasAudio(in: record.folderURL) else {
            return "Audio unavailable"
        }
        switch status {
        // Older crash interruptions are never sent on their own (RecoveryScanner).
        case .queuedForRetry where record.errorCode == "recovered":
            return "Recovered recording — Retry to transcribe it"
        case .queuedForRetry: return waitingTitle(record, detail: detail)
        case .failed where Self.retriesItself(record.errorCode): return waitingTitle(record, detail: detail)
        case .failed where record.errorCode == "tooNoisy":
            return "Too noisy — no speech heard"
        case .failed where record.errorCode == "bad_request": return "Couldn't process this one"
        case .failed where record.errorCode == "account_action":
            return "Check account access or credits, then press Retry"
        case .failed where record.errorCode == "manual_retry":
            return "Check your service settings, then press Retry"
        case .failed where record.errorCode == "no_speech": return "No speech heard — Retry to transcribe it anyway"
        case .failed where record.errorCode == "empty": return "The model heard no words — Retry to ask again"
        case .failed where record.errorCode == "retry_exhausted": return "Couldn't transcribe after several tries — Retry to try again"
        case .failed where record.errorCode == "audio_unreadable": return "This recording's audio couldn't be read"
        case .failed: return "Transcription failed"
        default: return "Recovered recording"
        }
    }

    private func row(_ record: DictationRecord) -> some View {
        Button {
            detailRecord = record
        } label: {
            HStack(spacing: JotUI.Spacing.s) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(record.displayText.isEmpty ? "—" : String(record.displayText.prefix(110)))
                        .jotFont(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    HStack(spacing: JotUI.Spacing.xs) {
                        if let app = record.targetAppName {
                            Text(app)
                        }
                        if let duration = record.durationSeconds {
                            Text(String(format: "%.0fs", duration))
                        }
                        Text(record.startedAt.formatted(date: .omitted, time: .shortened))
                        if record.isPartial {
                            Text("Some words may be missing")
                        }
                    }
                    .jotFont(.labelSmall)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                statusChip(record)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Copy") { copyFailed = !PasteInserter.shared.copyOnly(record.displayText) }
            if FileLayout.hasAudio(in: record.folderURL) {
                Button("Retry Transcription") { onRetry(record) }
            }
            Divider()
            Button("Delete", role: .destructive) {
                delete([record])
                reload()
            }
        }
    }

    @ViewBuilder
    private func statusChip(_ record: DictationRecord) -> some View {
        switch SessionMeta.Status(rawValue: record.status) {
        case .awaitingChip:
            PillChip(text: "Wasn't pasted", color: .secondary)
        case .recovered:
            PillChip(text: "Recovered", color: JotUI.Colors.primary)
        case .heldSecure:
            PillChip(text: "Kept — secure field", color: .secondary)
        case .cancelled:
            PillChip(text: "Cancelled", color: .secondary)
        default:
            EmptyView()
        }
    }

    /// Human words, never raw enum values, in the detail sheet.
    static func statusDisplayName(_ record: DictationRecord) -> String {
        let name = plainStatusName(record)
        return record.isPartial ? "\(name) — some words may be missing" : name
    }

    private static func plainStatusName(_ record: DictationRecord) -> String {
        switch SessionMeta.Status(rawValue: record.status) {
        case .inserted: return "Inserted at the cursor"
        case .copiedToClipboard: return "Copied to the clipboard"
        case .awaitingChip: return "Wasn't pasted"
        case .recovered: return "Recovered — use Copy to grab the text"
        case .heldSecure: return "Kept — secure field blocked insertion"
        case .queuedForRetry: return attentionTitle(record, detail: true)
        case .cancelled: return "Cancelled"
        case .failed: return retriesItself(record.errorCode) ? attentionTitle(record, detail: true) : "Failed"
        case .silent: return "No speech detected"
        case .recording, .recorded, .transcribing, .none: return record.status
        }
    }

    private var emptyState: some View {
        VStack(spacing: JotUI.Spacing.m) {
            Spacer()
            HStack(spacing: 5) {
                ForEach(0..<4, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 3)
                        .fill(JotUI.Colors.brandQuad[index])
                        .frame(width: 6, height: [18, 30, 24, 14][index])
                }
            }
            Text("Nothing here yet")
                .jotFont(.title)
            Text("Hold \(settings.hotkeyKey.displayName) and say hello.")
                .jotFont(.body)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Actions

    private func delete(_ selection: [DictationRecord]) {
        deletionFailed = false
        for record in selection {
            if !store.delete(id: record.id, removeFolder: true) { deletionFailed = true }
        }
    }

    /// The list alone. The totals above it read every transcript ever kept, and
    /// a search does not change them.
    private func reloadRecords() {
        records = store.records(matching: query.isEmpty ? nil : query)
    }

    private func reload() {
        reloadRecords()
        stats = store.stats()
        // An open sheet follows the row. Left on the copy taken when it opened,
        // a retry that landed meanwhile stayed invisible, and Fix then edited
        // the text the retry had replaced and saved it back over the new one.
        // Looked up by id, not in `records`: the search may filter it out.
        if let open = detailRecord {
            do {
                let current = try store.record(id: open.id)
                if current != open { detailRecord = current } // nil: deleted, so the sheet closes
            } catch {
                // Unreadable is not gone: closing here threw away a half-typed fix.
                Log.history.error("History: couldn't re-read the open row: \(error)")
            }
        }
    }

}

// MARK: - Detail sheet

private struct RecordDetailSheet: View {
    let record: DictationRecord
    let onRetry: () -> Void
    let onSave: (DictationRecord, _ original: String, _ fixed: String) -> HistoryCorrection
    let onDelete: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showRaw = false
    @State private var copyFailed = false
    @State private var editor = HistoryDraft()
    @State private var audioPlayer = AudioClipPlayer()

    var body: some View {
        VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
            HStack {
                // Native smart transcription formats as it transcribes, so on the
                // default path there is no separate raw text to compare against —
                // the two tabs would be byte-identical. A segmented control whose
                // halves match reads as broken, so it only appears when a second
                // model actually rewrote something.
                if editor.editing {
                    Text("Your draft").jotFont(.label)
                        .accessibilityHidden(true)
                } else if hasDistinctRaw {
                    Picker("", selection: $showRaw) {
                        Text("Cleaned").tag(false)
                        Text("Raw").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 170)
                }
                Spacer()
                if editor.editing {
                    Button("Cancel") { editor.cancel() }
                        .keyboardShortcut(.cancelAction)
                    if editor.conflict == nil {
                        Button("Save") { editor.save(using: onSave) }
                            .keyboardShortcut("s", modifiers: .command)
                    }
                } else if !shown.displayText.isEmpty {
                    Button {
                        editor.begin(on: shown)
                        showRaw = false
                        copyFailed = false
                    } label: {
                        Label("Fix", systemImage: "pencil")
                    }
                    .help("Correct a word and \(AppIdentity.displayName) learns it for next time")
                    Button {
                        copyFailed = !PasteInserter.shared.copyOnly(shownText)
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                }
            }

            if copyFailed {
                CaptionText("Couldn’t copy. Select the text below and press ⌘C.", isError: true)
            }
            if editor.editing {
                TextEditor(text: $editor.text)
                    .jotFont(.bodyLarge)
                    .accessibilityLabel("Your draft")
                    .frame(minHeight: JotUI.Settings.historyTextMinHeight, maxHeight: JotUI.Settings.historyTextMaxHeight)
                if let latest = editor.conflict {
                    VStack(alignment: .leading, spacing: JotUI.Spacing.xs) {
                        Text("New text in History").jotFont(.label)
                        ScrollView {
                            Text(latest.displayText)
                                .jotFont(.body)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: JotUI.Settings.historyConflictHeight)
                    }
                    .padding(JotUI.Spacing.s)
                    .background(JotUI.Colors.surfaceContainer, in: RoundedRectangle(cornerRadius: JotUI.Radius.small))
                    Text("The transcript changed while you were editing. Keeping your draft replaces the new text.")
                        .jotFont(.body)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Start from the new text") { editor.begin(on: latest) }
                        Button("Keep my draft") { editor.save(replacing: latest, using: onSave) }
                    }
                } else {
                    Text("Fix the words it got wrong. Names and terms you correct are added to your Dictionary.")
                        .jotFont(.labelSmall)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if shown.displayText.isEmpty, let message = record.errorMessage, !message.isEmpty {
                ScrollView {
                    Text(message)
                        .jotFont(.body)
                        .foregroundStyle(JotUI.Colors.error)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 80, maxHeight: 200)
            } else {
                ScrollView {
                    Text(shownText)
                        .jotFont(.bodyLarge)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: JotUI.Settings.historyTextMinHeight, maxHeight: JotUI.Settings.historyTextMaxHeight)
            }

            HStack(spacing: JotUI.Spacing.s) {
                audioButton
                if FileLayout.hasAudio(in: record.folderURL) {
                    Button("Retry Transcription") { onRetry() }
                }
                Spacer()
                if !editor.editing {
                    Button(role: .destructive) { onDelete() } label: {
                        Image(systemName: "trash")
                    }
                    .help("Delete this dictation")
                }
            }

            if !editor.editing {
                Divider()
                details
                HStack {
                    Spacer()
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(JotUI.Spacing.l)
        .frame(width: JotUI.Settings.historyDetailWidth)
        // SwiftUI interactiveDismissDisabled (Apple, 2026-12-31) covers
        // user dismissal. Explicit actions must guard the draft separately.
        .interactiveDismissDisabled(editor.editing)
        .onDisappear { audioPlayer.stop() }
        .onChange(of: record) { editor.refresh(record) }
        .onChange(of: record.id) { audioPlayer.stop() }
    }

    private var details: some View {
        Grid(alignment: .leading, horizontalSpacing: JotUI.Spacing.l, verticalSpacing: JotUI.Spacing.xxs) {
            if let app = record.targetAppName {
                GridRow {
                    metaLabel("Dictated into"); metaValue(app)
                }
            }
            if let duration = record.durationSeconds {
                GridRow {
                    metaLabel("Duration"); metaValue(String(format: "%.1fs", duration))
                }
            }
            if let pipeline = record.pipelineSeconds {
                GridRow {
                    metaLabel("Pipeline"); metaValue(String(format: "%.2fs", pipeline))
                }
            }
            GridRow {
                metaLabel("Status"); metaValue(HistoryPane.statusDisplayName(record))
            }
            if let message = record.errorMessage, !message.isEmpty {
                GridRow {
                    metaLabel("Details"); metaValue(String(message.prefix(160)))
                }
            }
        }
    }

    private var shown: DictationRecord { editor.latest ?? record }

    private var hasDistinctRaw: Bool {
        guard let raw = shown.rawTranscript, let clean = shown.cleanedTranscript else { return false }
        return raw != clean
    }

    private var shownText: String {
        if showRaw && hasDistinctRaw { return shown.rawTranscript ?? "—" }
        return shown.displayText.isEmpty ? "—" : shown.displayText
    }

    @ViewBuilder
    private var audioButton: some View {
        let cafURL = FileLayout.audioCAF(in: record.folderURL)
        if audioPlayer.isPlaying || FileLayout.hasAudio(in: record.folderURL) {
            Button {
                if audioPlayer.isPlaying {
                    audioPlayer.stop()
                } else {
                    audioPlayer.play(url: cafURL)
                }
            } label: {
                Label(audioPlayer.isPlaying ? "Stop" : "Play Audio",
                      systemImage: audioPlayer.isPlaying ? "stop.fill" : "play.fill")
            }
            if audioPlayer.failed {
                Text("Couldn’t play audio")
                    .jotFont(.labelSmall)
                    .foregroundStyle(JotUI.Colors.error)
            }
        } else {
            Text("Audio unavailable")
                .jotFont(.labelSmall)
                .foregroundStyle(.secondary)
        }
    }

    private func metaLabel(_ text: String) -> some View {
        Text(text).jotFont(.labelSmall).foregroundStyle(.secondary)
    }

    private func metaValue(_ text: String) -> some View {
        Text(text).jotFont(.labelSmall)
    }
}

/// Bridges `AVAudioPlayerDelegate` into SwiftUI state so the Play/Stop button
/// resets cleanly when a clip finishes playing on its own.
@MainActor
@Observable
private final class AudioClipPlayer: NSObject, AVAudioPlayerDelegate {
    private var player: AVAudioPlayer?
    var isPlaying: Bool { player != nil }
    private(set) var failed = false

    func play(url: URL) {
        stop()
        do {
            let next = try AVAudioPlayer(contentsOf: url)
            next.delegate = self
            if next.play() {
                player = next
            } else {
                failed = true
            }
        } catch {
            failed = true
        }
    }

    func stop() {
        player?.delegate = nil
        player?.stop()
        player = nil
        failed = false
    }

    // Apple's AVAudioPlayerDelegate is main-actor isolated (2026-12-30).
    // Compare live instances here, before either address can be reused.
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        guard self.player === player else { return }
        self.player = nil
        failed = !flag
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        audioPlayerDidFinishPlaying(player, successfully: false)
    }
}
