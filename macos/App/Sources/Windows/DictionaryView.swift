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
import SwiftUI
import JotCore

/// The dictionary manager: teach it your words once, they're spelled right forever.
/// Terms bias the transcription service and ride in the cleanup prompt;
/// misspelling rules, and the casing of terms that enforce it, are applied
/// deterministically after every dictation, whichever service heard it.
struct DictionaryView: View {
    private let store = DictionaryStore()
    private let learningStore = LearningStore()

    @State private var entries: [DictionaryEntry] = []
    @State private var declined: [String] = []
    @State private var showingSkipped = false
    @State private var newTerm = ""
    @State private var newMisspelling = ""
    @State private var editingID: UUID?
    @State private var editTerm = ""
    @State private var editMisspelling = ""
    @State private var search = ""
    /// Transient feedback under the add row / in the footer ("Already in your
    /// dictionary", "Imported 12 words") — silence on a failed action reads as
    /// a broken button.
    @State private var feedback: String?
    @State private var feedbackClear: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            addRow
            if entries.isEmpty {
                emptyState
            } else {
                entryList
            }
            footer
        }
        .onAppear {
            reload()
            focusedField = .addTerm
        }
        // A word learned (or undone from the pill) while this is open must
        // show up without a relaunch.
        .onReceive(NotificationCenter.default.publisher(for: .jotDictionaryDidChange).receive(on: RunLoop.main)) { _ in
            reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: .jotLearningDidChange).receive(on: RunLoop.main)) { _ in
            declined = learningStore.load().declined
        }
    }

    private enum Field: Hashable { case addTerm, addMisspelling, editTerm, editMisspelling }
    @FocusState private var focusedField: Field?

    private var hasTerm: Bool { !newTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var addRow: some View {
        HStack(spacing: JotUI.Spacing.s) {
            termFields(
                placeholder: "Add a word or phrase…",
                term: $newTerm, misspelling: $newMisspelling,
                termFocus: .addTerm, misspellingFocus: .addMisspelling,
                onSubmit: add
            )
            Button(action: add) {
                Image(systemName: "plus.circle.fill")
                    .foregroundStyle(hasTerm ? JotUI.Colors.primary : JotUI.Colors.onSurfaceVariant)
            }
            .buttonStyle(.plain)
            .help("Add to your Dictionary")
            .accessibilityLabel("Add to your Dictionary")
            .disabled(!hasTerm && newMisspelling.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(JotUI.Spacing.s)
        .background(RoundedRectangle(cornerRadius: JotUI.Radius.medium).fill(JotUI.Colors.surfaceContainer))
        .padding(JotUI.Spacing.m)
    }

    @ViewBuilder
    private func termFields(
        placeholder: String,
        term: Binding<String>,
        misspelling: Binding<String>,
        termFocus: Field,
        misspellingFocus: Field,
        onSubmit: @escaping () -> Void
    ) -> some View {
        TextField(placeholder, text: term)
            .textFieldStyle(.plain)
            .jotFont(.body)
            .focused($focusedField, equals: termFocus)
            .onSubmit(onSubmit)
        // Two plain fields in one strip read as one box without a divider.
        Divider()
        TextField("Usually heard as… (optional)", text: misspelling)
            .textFieldStyle(.plain)
            .jotFont(.body)
            .foregroundStyle(JotUI.Colors.onSurfaceVariant)
            .focused($focusedField, equals: misspellingFocus)
            .onSubmit(onSubmit)
    }

    private var filtered: [DictionaryEntry] {
        // Same order the pipeline uses (starred, then manual/CSV, then learned).
        let base = DictionaryStore.prioritized(entries)
        guard !search.isEmpty else { return base }
        return base.filter {
            $0.term.localizedCaseInsensitiveContains(search)
                || ($0.misspelling?.localizedCaseInsensitiveContains(search) ?? false)
        }
    }

    private var entryList: some View {
        List(filtered) { entry in
            if editingID == entry.id {
                editRow(for: entry)
            } else {
                displayRow(for: entry)
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .searchable(text: $search, placement: .automatic, prompt: "Search")
    }

    private func displayRow(for entry: DictionaryEntry) -> some View {
        HStack(spacing: JotUI.Spacing.s) {
            Button {
                store.toggleStar(id: entry.id)
                reload()
            } label: {
                Image(systemName: entry.starred ? "star.fill" : "star")
                    .foregroundStyle(entry.starred ? JotUI.Colors.gYellow : JotUI.Colors.onSurfaceVariant.opacity(JotUI.StateLayer.inactiveIcon))
            }
            .buttonStyle(.plain)
            .help("Starred words are prioritized")
            .accessibilityLabel(entry.starred ? "Unstar \(entry.term)" : "Star \(entry.term)")

            VStack(alignment: .leading, spacing: JotUI.Settings.lineGap) {
                HStack(spacing: JotUI.Spacing.xxs) {
                    Text(entry.term)
                        .jotFont(.body)
                        .foregroundStyle(JotUI.Colors.onSurface)
                    if entry.source == .auto {
                        Image(systemName: "sparkles")
                            .jotFont(.labelSmall)
                            .foregroundStyle(JotUI.Colors.primary)
                            .help("Learned from your edits — remove it to undo")
                            .accessibilityLabel("Learned from your edits")
                    }
                }
                if let misspelling = entry.misspelling, !misspelling.isEmpty {
                    Text("\"\(misspelling)\" → \(entry.term)")
                        .jotFont(.labelSmall)
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { beginEdit(entry) }

            Spacer()
            Button {
                beginEdit(entry)
            } label: {
                Image(systemName: "pencil")
                    .jotFont(.labelSmall)
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant.opacity(JotUI.StateLayer.inactiveIcon))
            }
            .buttonStyle(.plain)
            .help("Edit word or \"heard as\" spelling")
            .accessibilityLabel("Edit \(entry.term)")

            Button {
                store.toggleCasing(id: entry.id)
                reload()
            } label: {
                Image(systemName: "textformat")
                    .jotFont(.labelSmall)
                    .foregroundStyle(entry.enforcesCasing ? JotUI.Colors.primary : JotUI.Colors.onSurfaceVariant.opacity(JotUI.StateLayer.inactiveIcon))
            }
            .buttonStyle(.plain)
            .help(entry.enforcesCasing
                  ? "Always written \"\(entry.term)\", whatever casing the model heard — click to stop"
                  : "Casing not enforced — click to always write \"\(entry.term)\" exactly")
            .accessibilityLabel(entry.enforcesCasing ? "Casing enforced" : "Casing not enforced")
            Button {
                // Removing a learned word IS the undo: it also stops the
                // same edit from teaching it straight back.
                if entry.source == .auto {
                    store.undoLearned(id: entry.id)
                } else {
                    store.remove(id: entry.id)
                }
                reload()
            } label: {
                Image(systemName: "xmark")
                    .jotFont(.labelSmall)
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant)
            }
            .buttonStyle(.plain)
            .help("Remove from your Dictionary")
            .accessibilityLabel("Remove \(entry.term)")
        }
        .padding(.vertical, JotUI.Settings.lineGap)
    }

    private func editRow(for entry: DictionaryEntry) -> some View {
        HStack(spacing: JotUI.Spacing.xs) {
            termFields(
                placeholder: "Word or phrase…",
                term: $editTerm, misspelling: $editMisspelling,
                termFocus: .editTerm, misspellingFocus: .editMisspelling,
                onSubmit: { saveEdit(for: entry) }
            )
            Button {
                saveEdit(for: entry)
            } label: {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(
                        editTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? JotUI.Colors.onSurfaceVariant
                            : JotUI.Colors.primary
                    )
            }
            .buttonStyle(.plain)
            .help("Save changes")
            .accessibilityLabel("Save changes")
            Button(action: cancelEdit) {
                Image(systemName: "xmark.circle")
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant)
            }
            .buttonStyle(.plain)
            .help("Cancel editing")
            .accessibilityLabel("Cancel editing")
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, JotUI.Spacing.xs)
        .padding(.vertical, JotUI.Spacing.xxs)
        .background(RoundedRectangle(cornerRadius: JotUI.Radius.small).fill(JotUI.Colors.surfaceContainer))
        .onExitCommand(perform: cancelEdit)
    }

    private var emptyState: some View {
        VStack(spacing: JotUI.Spacing.s) {
            Spacer()
            Image(systemName: "character.book.closed")
                .font(.system(size: JotUI.Dictionary.emptyGlyph))
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
            Text("Teach it your words")
                .jotFont(.title)
                .foregroundStyle(JotUI.Colors.onSurface)
            Text("Names, jargon, product terms — add them once,\nthey're spelled right in every dictation.")
                .jotFont(.body)
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var autoEntryCount: Int {
        entries.filter { $0.source == .auto }.count
    }

    private static func wordCount(_ n: Int) -> String {
        "\(n) \(n == 1 ? "word" : "words")"
    }

    private var footerSummary: String {
        var parts = [Self.wordCount(entries.count)]
        if entries.count > DictionaryStore.maxVocabularyTerms {
            parts.append("top \(DictionaryStore.maxVocabularyTerms) bias recognition")
        }
        if autoEntryCount >= DictionaryStore.maxLearnedEntries {
            parts.append("learned words full (\(autoEntryCount)/\(DictionaryStore.maxLearnedEntries))")
        }
        return parts.joined(separator: " · ")
    }

    private var footerHelp: String {
        var clauses: [String] = []
        if entries.count > DictionaryStore.maxVocabularyTerms {
            clauses.append("Only the first \(DictionaryStore.maxVocabularyTerms) words (starred, then added by you, then learned) are sent to guide recognition. \"Heard as\" spellings and enforced casing apply to every dictation.")
        }
        if autoEntryCount >= DictionaryStore.maxLearnedEntries {
            clauses.append("Learning from your edits stops at \(DictionaryStore.maxLearnedEntries) learned words. Remove or edit learned entries to free room.")
        }
        return clauses.joined(separator: " ")
    }

    private var footer: some View {
        HStack {
            Text(feedback ?? footerSummary)
                .jotFont(.labelSmall)
                .foregroundStyle(feedback == nil ? JotUI.Colors.onSurfaceVariant : JotUI.Colors.primary)
                .help(feedback == nil ? footerHelp : "")
            if !declined.isEmpty {
                Button("\(declined.count) skipped") {
                    showingSkipped.toggle()
                }
                .jotFont(.labelSmall)
                .help("Words you undid. \(AppIdentity.displayName) won't learn them again unless you allow them")
                .popover(isPresented: $showingSkipped, arrowEdge: .top) {
                    skippedPopover
                }
            }
            Spacer()
            Button("Import CSV…", action: importCSV)
                .jotFont(.labelSmall)
            Button("Export CSV…", action: exportCSV)
                .jotFont(.labelSmall)
                .disabled(entries.isEmpty)
        }
        .buttonStyle(.link)
        .padding(JotUI.Spacing.m)
    }

    private var skippedPopover: some View {
        VStack(alignment: .leading, spacing: JotUI.Spacing.xs) {
            HStack {
                Text("Words not to learn")
                    .jotFont(.label)
                    .foregroundStyle(JotUI.Colors.onSurface)
                Spacer()
                if declined.count > 1 {
                    Button("Allow All") {
                        learningStore.allowAll()
                        declined = []
                        showingSkipped = false
                    }
                    .buttonStyle(.link)
                    .jotFont(.labelSmall)
                }
            }
            Text("Words you undid won't be learned again automatically.")
                .jotFont(.labelSmall)
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: JotUI.Spacing.xxs) {
                    ForEach(declined.reversed(), id: \.self) { term in
                        HStack {
                            Text(term)
                                .jotFont(.body)
                                .foregroundStyle(JotUI.Colors.onSurface)
                                .lineLimit(1)
                            Spacer()
                            Button("Allow") {
                                learningStore.allow(term: term)
                                declined = learningStore.load().declined
                                if declined.isEmpty { showingSkipped = false }
                            }
                            .buttonStyle(.link)
                            .jotFont(.labelSmall)
                        }
                    }
                }
            }
            .frame(maxHeight: JotUI.Dictionary.skippedListMaxHeight)
        }
        .padding(JotUI.Spacing.s)
        .frame(width: JotUI.Dictionary.skippedPopoverWidth)
    }

    // MARK: - Actions

    private func add() {
        guard hasTerm else {
            showFeedback("Type the correct spelling in the first box")
            focusedField = .addTerm
            return
        }
        let trimmedTerm = newTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        let casing = DictionaryEntry.defaultEnforcesCasing(
            trimmedTerm, isOrdinaryWord: SystemLexicon.isOrdinaryWord
        )
        guard store.add(
            term: newTerm, misspelling: newMisspelling.isEmpty ? nil : newMisspelling, enforceCasing: casing
        ) else {
            showRejectionFeedback(for: trimmedTerm)
            return
        }
        warnIfMisspellingIgnored(raw: newMisspelling, verb: "Added", term: trimmedTerm) {
            $0.term.lowercased() == trimmedTerm.lowercased()
        }
        newTerm = ""
        newMisspelling = ""
        focusedField = .addTerm
        reload()
    }

    private func beginEdit(_ entry: DictionaryEntry) {
        editingID = entry.id
        editTerm = entry.term
        editMisspelling = entry.misspelling ?? ""
        focusedField = .editTerm
    }

    private func cancelEdit() {
        editingID = nil
        editTerm = ""
        editMisspelling = ""
    }

    private func saveEdit(for entry: DictionaryEntry) {
        let trimmedTerm = editTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard store.update(
            id: entry.id,
            term: editTerm,
            misspelling: editMisspelling.isEmpty ? nil : editMisspelling,
            isOrdinaryWord: SystemLexicon.isOrdinaryWord
        ) else {
            showRejectionFeedback(for: trimmedTerm)
            return
        }
        warnIfMisspellingIgnored(raw: editMisspelling, verb: "Saved", term: trimmedTerm) {
            $0.id == entry.id
        }
        cancelEdit()
        reload()
    }

    private func showRejectionFeedback(for trimmedTerm: String) {
        if trimmedTerm.isEmpty {
            showFeedback("Word can't be empty")
        } else if trimmedTerm.count > 60 {
            showFeedback("Terms can be at most 60 characters")
        } else {
            showFeedback("Already in your Dictionary")
        }
    }

    private func warnIfMisspellingIgnored(
        raw: String, verb: String, term: String, find: (DictionaryEntry) -> Bool
    ) {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let saved = store.entries().first(where: find),
              saved.misspelling == nil else { return }
        showFeedback("\(verb) \"\(term)\" — ignored invalid \"heard as\" spelling")
    }

    private func reload() {
        entries = store.entries()
        declined = learningStore.load().declined
        if let editingID, !entries.contains(where: { $0.id == editingID }) {
            cancelEdit()
        }
    }

    private func showFeedback(_ message: String) {
        feedback = message
        // Only the latest message's timer may clear it: an earlier one would
        // cut a newer message short.
        feedbackClear?.cancel()
        feedbackClear = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            feedback = nil
        }
    }

    private func importCSV() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText, .plainText]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let data = try? Data(contentsOf: url), let csv = DictionaryStore.decodeCSV(data) else {
            Log.ui.error("Dictionary: couldn't read CSV file")
            showFeedback("Couldn't read that file — save it as UTF-8 CSV")
            return
        }
        let result = store.importCSV(csv, isOrdinaryWord: SystemLexicon.isOrdinaryWord)
        Log.ui.info("Dictionary: imported \(result.imported) entries, left out \(result.leftOut)")
        reload()
        if result.leftOut > 0 {
            showFeedback("Imported \(Self.wordCount(result.imported)) — import the file again for \(result.leftOut) more")
        } else {
            showFeedback(result.imported == 0 ? "Nothing new to import" : "Imported \(Self.wordCount(result.imported))")
        }
    }

    private func exportCSV() {
        let panel = NSSavePanel()
        let prefix = AppIdentity.storageFolderName
            .lowercased()
            .replacingOccurrences(of: " ", with: "-")
        panel.nameFieldStringValue = "\(prefix)-dictionary.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try store.exportCSV().write(to: url, atomically: true, encoding: .utf8)
            showFeedback("Exported \(Self.wordCount(entries.count))")
        } catch {
            Log.ui.error("Dictionary export failed: \(error)")
            showFeedback("Export failed — couldn't write the file")
        }
    }
}
