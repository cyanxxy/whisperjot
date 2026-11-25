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
import SwiftUI
import JotCore

/// The History pane of the main window: proof that nothing is ever lost.
/// Stats up top, day-grouped searchable list, row → detail sheet with
/// Cleaned/Raw, audio playback, retry, delete, and fixing the text.
struct HistoryPane: View {
    let store: HistoryStore
    let onRetry: (DictationRecord) -> Void
    /// Saves the user's fix and learns the words they corrected, against the
    /// text the edit started from.
    let onCorrect: (DictationRecord, _ original: String, _ fixed: String) -> Void

    @State private var query = ""
    @State private var records: [DictationRecord] = []
    @State private var stats = HistoryStore.Stats(totalWords: 0, totalDictations: 0, averageWPM: 0)
    @State private var detailRecord: DictationRecord?
    @State private var showAllAttention = false
    @State private var confirmingDiscardAll = false
    @State private var hotkeyName = SettingsStore().hotkeyKey.displayName
    @Environment(\.colorScheme) private var scheme
    private var grad: CGFloat { scheme == .dark ? 25 : 0 }

    var body: some View {
        VStack(spacing: 0) {
            header
            if records.isEmpty {
                emptyState
            } else {
                recordList
            }
        }
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: .gtSettingDidChange).receive(on: RunLoop.main)) { note in
            if note.object as? String == "hotkeyKey" {
                hotkeyName = SettingsStore().hotkeyKey.displayName
            }
        }
        // Live pane: dictations landing, retries draining, and deletions all
        // announce themselves — no polling, no guessed delays.
        .onReceive(
            NotificationCenter.default.publisher(for: .gtHistoryDidChange)
                .debounce(for: .milliseconds(250), scheduler: RunLoop.main)
        ) { _ in
            // Background changes (a dictation landing, a retry draining)
            // animate in; search keystrokes below reload without animation.
            withAnimation(JotMotion.defaultEffects) { reload() }
        }
        .sheet(item: $detailRecord) { record in
            RecordDetailSheet(
                record: record,
                onRetry: { onRetry(record) },
                onSave: { original, fixed in onCorrect(record, original, fixed) },
                onDelete: {
                    store.delete(id: record.id, removeFolder: true)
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
                    .font(JotUI.TypeScale.body(grad: grad))
                    .onChange(of: query) { _, _ in reload() }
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
                .font(JotUI.TypeScale.title(grad: grad))
                .monospacedDigit()
                // A dictation landing while the pane is open rolls the counts
                // up rather than cutting to the new number.
                .contentTransition(.numericText())
            Text(label)
                .font(JotUI.TypeScale.labelSmall(grad: grad))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - List

    private var groupedTimeline: [(day: String, items: [DictationRecord])] {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.doesRelativeDateFormatting = true
        var groups: [(String, [DictationRecord])] = []
        for record in timeline {
            let day = formatter.string(from: record.startedAt)
            if groups.last?.0 == day {
                groups[groups.count - 1].1.append(record)
            } else {
                groups.append((day, [record]))
            }
        }
        return groups.map { (day: $0.0, items: $0.1) }
    }

    /// Rows needing action (retryable) — pinned above the timeline of words.
    private var attention: [DictationRecord] {
        records.filter { record in
            record.displayText.isEmpty || SessionMeta.Status(rawValue: record.status) == .queuedForRetry
                || SessionMeta.Status(rawValue: record.status) == .failed
        }
    }

    private var timeline: [DictationRecord] {
        records.filter { record in
            !record.displayText.isEmpty && SessionMeta.Status(rawValue: record.status) != .queuedForRetry
                && SessionMeta.Status(rawValue: record.status) != .failed
        }
    }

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
                        .font(JotUI.TypeScale.labelSmall(grad: grad))
                    }
                } header: {
                    HStack(spacing: JotUI.Spacing.xxs) {
                        Circle().fill(JotUI.Colors.gYellow).frame(width: 6, height: 6)
                        Text("Needs attention (\(attention.count))")
                            .font(JotUI.TypeScale.labelSmall(grad: grad))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Discard All") {
                            confirmingDiscardAll = true
                        }
                        .buttonStyle(.link)
                        .font(JotUI.TypeScale.labelSmall(grad: grad))
                        .confirmationDialog(
                            "Discard all \(attention.count) recordings that need attention? Their audio will be deleted.",
                            isPresented: $confirmingDiscardAll
                        ) {
                            Button("Discard \(attention.count) Recordings", role: .destructive) {
                                for record in attention {
                                    store.delete(id: record.id, removeFolder: true)
                                }
                                reload()
                            }
                        }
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
                        .font(JotUI.TypeScale.labelSmall(grad: grad))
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
                    Text(attentionTitle(record))
                        .font(JotUI.TypeScale.body(grad: grad))
                        .foregroundStyle(.primary)
                    if let message = record.errorMessage, !message.isEmpty {
                        Text(message)
                            .font(JotUI.TypeScale.labelSmall(grad: grad))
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
                    .font(JotUI.TypeScale.labelSmall(grad: grad))
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open details and audio")
            // Retry needs something to retry: no audio and no transcript is a
            // dead-end button that can only re-fail (production pass 2).
            if audioExists(record) || record.rawTranscript != nil {
                Button("Retry") {
                    onRetry(record)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            Button {
                store.delete(id: record.id, removeFolder: true)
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

    private func audioExists(_ record: DictationRecord) -> Bool {
        FileManager.default.fileExists(atPath: FileLayout.audioCAF(in: record.folderURL).path)
    }

    private func attentionTitle(_ record: DictationRecord) -> String {
        switch SessionMeta.Status(rawValue: record.status) {
        // Older crash interruptions are never sent on their own (RecoveryScanner).
        case .queuedForRetry where record.errorCode == "recovered":
            return "Recovered recording — Retry to transcribe it"
        case .queuedForRetry: return "Waiting for network"
        case .cancelled:
            // Only claim "audio kept" when it actually is (retention truth).
            return audioExists(record)
                ? "Cancelled recording — audio kept"
                : "Cancelled recording — audio deleted by your retention setting"
        case .failed where record.errorCode == "audio_purged":
            return "Audio was deleted by your retention setting"
        case .failed where record.errorCode == "tooNoisy":
            return "Too noisy — no speech heard"
        case .failed where record.errorCode == "bad_request": return "Couldn't process this one"
        case .failed where record.errorCode == "model": return "Model not available — see Settings → Transcription"
        case .failed where record.errorCode == "auth": return "API key was rejected — retries once you fix it in Settings → Transcription"
        case .failed where record.errorCode == "quota": return "Daily quota reached — retries automatically tomorrow"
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
                        .font(JotUI.TypeScale.body(grad: grad))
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
                    .font(JotUI.TypeScale.labelSmall(grad: grad))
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
            Button("Copy") { copy(record) }
            Button("Retry Transcription") { onRetry(record) }
            Divider()
            Button("Delete", role: .destructive) {
                store.delete(id: record.id, removeFolder: true)
                reload()
            }
        }
    }

    @ViewBuilder
    private func statusChip(_ record: DictationRecord) -> some View {
        // Timeline rows all carry words; only paste-state chips remain relevant
        // (failures live in the Needs-attention shelf above).
        switch SessionMeta.Status(rawValue: record.status) {
        case .awaitingChip:
            // Only trustworthy for a few minutes — the clipboard moves on.
            if Date().timeIntervalSince(record.startedAt) < 300 {
                chip("Ready to paste", color: JotUI.Colors.primary)
            } else {
                chip("Wasn't pasted", color: Color.secondary)
            }
        case .recovered:
            chip("Recovered", color: JotUI.Colors.primary)
        case .heldSecure:
            chip("Kept — secure field", color: Color.secondary)
        case .cancelled:
            chip("Cancelled", color: Color.secondary)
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
        case .awaitingChip: return "Ready to paste"
        case .recovered: return "Recovered — use Copy to grab the text"
        case .heldSecure: return "Kept — secure field blocked insertion"
        case .queuedForRetry: return "Queued — retries automatically"
        case .cancelled: return "Cancelled"
        case .failed: return "Failed"
        case .silent: return "No speech detected"
        case .recording, .recorded, .transcribing, .none: return record.status
        }
    }

    private func chip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(JotUI.TypeScale.labelSmall(grad: grad))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.12)))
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
                .font(JotUI.TypeScale.title(grad: grad))
            Text("Hold \(hotkeyName) and say hello.")
                .font(JotUI.TypeScale.body(grad: grad))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Actions

    private func copy(_ record: DictationRecord) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(record.displayText, forType: .string)
    }

    private func reload() {
        records = store.records(matching: query.isEmpty ? nil : query)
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
    let onSave: (_ original: String, _ fixed: String) -> Void
    let onDelete: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var showRaw = false
    @State private var editing = false
    @State private var draft = ""
    /// The text the draft started from. Kept apart from `editableText` because
    /// a retry can replace the row while the editor is open.
    @State private var draftBase = ""
    /// The fix just saved; the record handed in predates it.
    @State private var savedText: String?
    @StateObject private var audioPlayer = AudioClipPlayer()
    private var grad: CGFloat { scheme == .dark ? 25 : 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
            HStack {
                // Native smart transcription formats as it transcribes, so on the
                // default path there is no separate raw text to compare against —
                // the two tabs would be byte-identical. A segmented control whose
                // halves match reads as broken, so it only appears when a second
                // model actually rewrote something.
                if hasDistinctRaw && !editing {
                    Picker("", selection: $showRaw) {
                        Text("Cleaned").tag(false)
                        Text("Raw").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 170)
                }
                Spacer()
                if editing {
                    Button("Cancel") { editing = false }
                    Button("Save") {
                        let fixed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                        editing = false
                        guard !fixed.isEmpty, fixed != draftBase, fixed != editableText else { return }
                        savedText = fixed
                        // Learning compares against what the user actually edited.
                        onSave(draftBase, fixed)
                    }
                    .keyboardShortcut("s", modifiers: .command)
                } else {
                    if !editableText.isEmpty {
                        Button {
                            startEditing()
                            showRaw = false
                            editing = true
                        } label: {
                            Label("Fix", systemImage: "pencil")
                        }
                        .help("Correct a word and \(AppIdentity.displayName) learns it for next time")
                    }
                    if !editableText.isEmpty {
                        Button {
                            let pasteboard = NSPasteboard.general
                            pasteboard.clearContents()
                            pasteboard.setString(shownText, forType: .string)
                        } label: {
                            Label("Copy", systemImage: "doc.on.doc")
                        }
                    }
                }
            }

            if editing {
                TextEditor(text: $draft)
                    .font(JotUI.TypeScale.bodyLarge(grad: grad))
                    .frame(minHeight: 120, maxHeight: 260)
                if editableText != draftBase {
                    // A retry finished under the open editor. Saving still keeps
                    // the user's version, but they must know it replaces new text.
                    HStack {
                        Text("A retry replaced this text while you were editing. Saving keeps your version.")
                            .font(JotUI.TypeScale.labelSmall(grad: grad))
                        Button("Start from the new text", action: startEditing)
                    }
                }
                Text("Fix the words it got wrong. Names and terms you correct are added to your Dictionary.")
                    .font(JotUI.TypeScale.labelSmall(grad: grad))
                    .foregroundStyle(.secondary)
            } else if editableText.isEmpty, let message = record.errorMessage, !message.isEmpty {
                ScrollView {
                    Text(message)
                        .font(JotUI.TypeScale.body(grad: grad))
                        .foregroundStyle(JotUI.Colors.error)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 80, maxHeight: 200)
            } else {
                ScrollView {
                    Text(shownText)
                        .font(JotUI.TypeScale.bodyLarge(grad: grad))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 120, maxHeight: 260)
            }

            HStack(spacing: JotUI.Spacing.s) {
                audioButton
                Button("Retry Transcription") { onRetry() }
                Spacer()
                Button(role: .destructive) { onDelete() } label: {
                    Image(systemName: "trash")
                }
                .help("Delete this dictation")
            }

            Divider()

            Grid(alignment: .leading, horizontalSpacing: JotUI.Spacing.l, verticalSpacing: 4) {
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

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(JotUI.Spacing.l)
        .frame(width: 520)
        .onDisappear { audioPlayer.stop() }
        // The pane hands in the row as it is now. Once that carries the saved
        // fix, or a retry's newer text, the local copy would only mask it.
        .onChange(of: record) { savedText = nil }
        .onChange(of: record.id) { audioPlayer.stop() }
    }

    private func startEditing() {
        draft = editableText
        draftBase = editableText
        editing = true
    }

    private var hasDistinctRaw: Bool {
        guard let raw = record.rawTranscript, let clean = record.cleanedTranscript else { return false }
        return raw != clean
    }

    private var shownText: String {
        (showRaw && hasDistinctRaw) ? (record.rawTranscript ?? "—")
                : (savedText ?? record.cleanedTranscript ?? record.rawTranscript ?? "—")
    }

    /// What a fix starts from and is compared against.
    private var editableText: String {
        savedText ?? record.displayText
    }

    @ViewBuilder
    private var audioButton: some View {
        let cafURL = FileLayout.audioCAF(in: record.folderURL)
        if FileManager.default.fileExists(atPath: cafURL.path) {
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
        } else {
            Text("Audio removed by retention policy")
                .font(JotUI.TypeScale.labelSmall(grad: grad))
                .foregroundStyle(.secondary)
        }
    }

    private func metaLabel(_ text: String) -> some View {
        Text(text).font(JotUI.TypeScale.labelSmall(grad: grad)).foregroundStyle(.secondary)
    }

    private func metaValue(_ text: String) -> some View {
        Text(text).font(JotUI.TypeScale.labelSmall(grad: grad))
    }
}

/// Bridges `AVAudioPlayerDelegate` into SwiftUI state so the Play/Stop button
/// resets cleanly when a clip finishes playing on its own.
@MainActor
private final class AudioClipPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var isPlaying = false
    private var player: AVAudioPlayer?

    func play(url: URL) {
        stop()
        guard let next = try? AVAudioPlayer(contentsOf: url) else { return }
        next.delegate = self
        if next.play() {
            player = next
            isPlaying = true
        }
    }

    func stop() {
        player?.stop()
        player = nil
        isPlaying = false
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finishedID = ObjectIdentifier(player)
        Task { @MainActor in
            if let current = self.player, ObjectIdentifier(current) == finishedID {
                self.player = nil
                self.isPlaying = false
            }
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let finishedID = ObjectIdentifier(player)
        Task { @MainActor in
            if let current = self.player, ObjectIdentifier(current) == finishedID {
                self.player = nil
                self.isPlaying = false
            }
        }
    }
}
