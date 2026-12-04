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
    @Environment(\.colorScheme) private var scheme
    private var grad: CGFloat { scheme.typeGrade }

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
            TextField("Add a word or phrase…", text: $newTerm)
                .textFieldStyle(.plain)
                .font(JotUI.TypeScale.body(grad: grad))
                .focused($focusedField, equals: .addTerm)
                .onSubmit(add)
            // Two plain fields in one strip read as one box: a click in the
            // middle landed in the optional one, and + stayed grey with no
            // word to add. The divider makes them two.
            Divider()
            TextField("Usually heard as… (optional)", text: $newMisspelling)
                .textFieldStyle(.plain)
                .font(JotUI.TypeScale.body(grad: grad))
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                .focused($focusedField, equals: .addMisspelling)
                .onSubmit(add)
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

    private var filtered: [FilteredEntry] {
        // Same order the pipeline uses (starred, then manual/CSV, then learned,
        // newest first within each) so the list reflects what gets prioritized.
        let base = DictionaryStore.prioritized(entries)
        let matching = search.isEmpty ? base : base.filter {
            $0.term.localizedCaseInsensitiveContains(search)
                || ($0.misspelling?.localizedCaseInsensitiveContains(search) ?? false)
        }
        return matching.map { FilteredEntry(entry: $0) }
    }

    private struct FilteredEntry: Identifiable {
        let entry: DictionaryEntry
        var id: UUID { entry.id }
    }

    private var entryList: some View {
        List(filtered) { item in
            let entry = item.entry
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
                        .font(JotUI.TypeScale.body(grad: grad))
                        .foregroundStyle(JotUI.Colors.onSurface)
                    if entry.source == .auto {
                        // Learned from an edit, not typed — say so, so a
                        // surprising entry has an obvious explanation.
                        Image(systemName: "sparkles")
                            .font(JotUI.TypeScale.labelSmall(grad: grad))
                            .foregroundStyle(JotUI.Colors.primary)
                            .help("Learned from your edits — remove it to undo")
                            .accessibilityLabel("Learned from your edits")
                    }
                }
                if let misspelling = entry.misspelling, !misspelling.isEmpty {
                    Text("\"\(misspelling)\" → \(entry.term)")
                        .font(JotUI.TypeScale.labelSmall(grad: grad))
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
                    .font(JotUI.TypeScale.labelSmall(grad: grad))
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
                    .font(JotUI.TypeScale.labelSmall(grad: grad))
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
                    .font(JotUI.TypeScale.labelSmall(grad: grad))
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
            TextField("Word or phrase…", text: $editTerm)
                .textFieldStyle(.plain)
                .font(JotUI.TypeScale.body(grad: grad))
                .focused($focusedField, equals: .editTerm)
                .onSubmit { saveEdit(for: entry) }
            Divider()
            TextField("Usually heard as… (optional)", text: $editMisspelling)
                .textFieldStyle(.plain)
                .font(JotUI.TypeScale.body(grad: grad))
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                .focused($focusedField, equals: .editMisspelling)
                .onSubmit { saveEdit(for: entry) }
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
                .font(JotUI.TypeScale.title(grad: grad))
                .foregroundStyle(JotUI.Colors.onSurface)
            Text("Names, jargon, product terms — add them once,\nthey're spelled right in every dictation.")
                .font(JotUI.TypeScale.body(grad: grad))
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var autoEntryCount: Int {
        entries.filter { $0.source == .auto }.count
    }

    private var footerSummary: String {
        var parts = ["\(entries.count) \(entries.count == 1 ? "word" : "words")"]
        if entries.count > DictionaryStore.maxVocabularyTerms {
            parts.append("top \(DictionaryStore.maxVocabularyTerms) bias recognition")
        }
        if autoEntryCount >= DictionaryStore.maxLearnedEntries {
            parts.append("learned words full (\(autoEntryCount)/\(DictionaryStore.maxLearnedEntries))")
        }
        return parts.joined(separator: " · ")
    }

    private var footerHelp: String {
        if entries.count > DictionaryStore.maxVocabularyTerms {
            return "Only the first \(DictionaryStore.maxVocabularyTerms) words (starred, then added by you, then learned) are sent to guide recognition. \"Heard as\" spellings and enforced casing apply to every dictation."
        }
        if autoEntryCount >= DictionaryStore.maxLearnedEntries {
            return "Learning from your edits stops at \(DictionaryStore.maxLearnedEntries) learned words. Remove or edit learned entries to free room."
        }
        return ""
    }

    private var footer: some View {
        HStack {
            Text(feedback ?? footerSummary)
                .font(JotUI.TypeScale.labelSmall(grad: grad))
                .foregroundStyle(feedback == nil ? JotUI.Colors.onSurfaceVariant : JotUI.Colors.primary)
                .help(feedback == nil ? footerHelp : "")
            if !declined.isEmpty {
                Button("\(declined.count) skipped") {
                    showingSkipped.toggle()
                }
                .font(JotUI.TypeScale.labelSmall(grad: grad))
                .help("Words you undid. \(AppIdentity.displayName) won't learn them again unless you allow them")
                .popover(isPresented: $showingSkipped, arrowEdge: .top) {
                    skippedPopover
                }
            }
            Spacer()
            Button("Import CSV…", action: importCSV)
                .font(JotUI.TypeScale.labelSmall(grad: grad))
            Button("Export CSV…", action: exportCSV)
                .font(JotUI.TypeScale.labelSmall(grad: grad))
                .disabled(entries.isEmpty)
        }
        .buttonStyle(.link)
        .padding(JotUI.Spacing.m)
    }

    private var skippedPopover: some View {
        VStack(alignment: .leading, spacing: JotUI.Spacing.xs) {
            HStack {
                Text("Words not to learn")
                    .font(JotUI.TypeScale.label(grad: grad))
                    .foregroundStyle(JotUI.Colors.onSurface)
                Spacer()
                if declined.count > 1 {
                    Button("Allow All") {
                        learningStore.allowAll()
                        declined = []
                        showingSkipped = false
                    }
                    .buttonStyle(.link)
                    .font(JotUI.TypeScale.labelSmall(grad: grad))
                }
            }
            Text("Words you undid won't be learned again automatically.")
                .font(JotUI.TypeScale.labelSmall(grad: grad))
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: JotUI.Spacing.xxs) {
                    ForEach(declined.reversed(), id: \.self) { term in
                        HStack {
                            Text(term)
                                .font(JotUI.TypeScale.body(grad: grad))
                                .foregroundStyle(JotUI.Colors.onSurface)
                                .lineLimit(1)
                            Spacer()
                            Button("Allow") {
                                learningStore.allow(term: term)
                                declined = learningStore.load().declined
                                if declined.isEmpty { showingSkipped = false }
                            }
                            .buttonStyle(.link)
                            .font(JotUI.TypeScale.labelSmall(grad: grad))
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
            // Only the "heard as" side is filled: say which box the word goes
            // in and put the cursor there, rather than doing nothing.
            showFeedback("Type the correct spelling in the first box")
            focusedField = .addTerm
            return
        }
        let trimmedTerm = newTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedMisspelling = newMisspelling.trimmingCharacters(in: .whitespacesAndNewlines)
        // The spelling dictionary decides whether one capitalised word is a
        // name ("Mansour") or an ordinary word ("Apple"); the shape alone
        // cannot, and the user can flip it on the row either way.
        let casing = DictionaryEntry.defaultEnforcesCasing(
            trimmedTerm, isOrdinaryWord: SystemLexicon.isOrdinaryWord
        )
        guard store.add(
            term: newTerm, misspelling: newMisspelling.isEmpty ? nil : newMisspelling, enforceCasing: casing
        ) else {
            showFeedback(trimmedTerm.count > 60 ? "Terms can be at most 60 characters" : "Already in your Dictionary")
            return
        }
        if !trimmedMisspelling.isEmpty,
           let saved = store.entries().first(where: { $0.term.lowercased() == trimmedTerm.lowercased() }),
           saved.misspelling == nil {
            showFeedback("Added \"\(trimmedTerm)\" — ignored invalid \"heard as\" spelling")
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
        let trimmedMisspelling = editMisspelling.trimmingCharacters(in: .whitespacesAndNewlines)
        guard store.update(
            id: entry.id,
            term: editTerm,
            misspelling: editMisspelling.isEmpty ? nil : editMisspelling
        ) else {
            if trimmedTerm.isEmpty {
                showFeedback("Word can't be empty")
            } else if trimmedTerm.count > 60 {
                showFeedback("Terms can be at most 60 characters")
            } else {
                showFeedback("Already in your Dictionary")
            }
            return
        }
        if !trimmedMisspelling.isEmpty,
           let updated = store.entries().first(where: { $0.id == entry.id }),
           updated.misspelling == nil {
            showFeedback("Saved \"\(trimmedTerm)\" — ignored invalid \"heard as\" spelling")
        }
        cancelEdit()
        reload()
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
        guard panel.runModal() == .OK, let url = panel.url,
              let csv = try? String(contentsOf: url, encoding: .utf8) else { return }
        let count = store.importCSV(csv, isOrdinaryWord: SystemLexicon.isOrdinaryWord)
        Log.ui.info("Dictionary: imported \(count) entries")
        reload()
        showFeedback(count == 0 ? "Nothing new to import" : "Imported \(count) \(count == 1 ? "word" : "words")")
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
            showFeedback("Exported \(entries.count) \(entries.count == 1 ? "word" : "words")")
        } catch {
            Log.ui.error("Dictionary export failed: \(error)")
            showFeedback("Export failed — couldn't write the file")
        }
    }
}
