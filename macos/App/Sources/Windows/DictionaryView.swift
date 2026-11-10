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

    @State private var entries: [DictionaryEntry] = []
    @State private var newTerm = ""
    @State private var newMisspelling = ""
    @State private var search = ""
    /// Transient feedback under the add row / in the footer ("Already in your
    /// dictionary", "Imported 12 words") — silence on a failed action reads as
    /// a broken button.
    @State private var feedback: String?
    @State private var feedbackClear: Task<Void, Never>?
    @Environment(\.colorScheme) private var scheme
    private var grad: CGFloat { scheme == .dark ? 25 : 0 }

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
            focusedField = .term
        }
        // A word learned (or undone from the pill) while this is open must
        // show up without a relaunch.
        .onReceive(NotificationCenter.default.publisher(for: .jotDictionaryDidChange).receive(on: RunLoop.main)) { _ in
            reload()
        }
    }

    private enum AddField { case term, misspelling }
    @FocusState private var focusedField: AddField?

    private var hasTerm: Bool { !newTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var addRow: some View {
        HStack(spacing: JotUI.Spacing.s) {
            TextField("Add a word or phrase…", text: $newTerm)
                .textFieldStyle(.plain)
                .font(JotUI.TypeScale.body(grad: grad))
                .focused($focusedField, equals: .term)
                .onSubmit(add)
            // Two plain fields in one strip read as one box: a click in the
            // middle landed in the optional one, and + stayed grey with no
            // word to add. The divider makes them two.
            Divider()
            TextField("Usually heard as… (optional)", text: $newMisspelling)
                .textFieldStyle(.plain)
                .font(JotUI.TypeScale.body(grad: grad))
                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                .focused($focusedField, equals: .misspelling)
                .onSubmit(add)
            Button(action: add) {
                Image(systemName: "plus.circle.fill")
                    .foregroundStyle(hasTerm ? JotUI.Colors.primary : JotUI.Colors.onSurfaceVariant)
            }
            .buttonStyle(.plain)
            .help("Add to your dictionary")
            .disabled(!hasTerm && newMisspelling.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(JotUI.Spacing.s)
        .background(RoundedRectangle(cornerRadius: JotUI.Radius.medium).fill(JotUI.Colors.surfaceContainer))
        .padding(JotUI.Spacing.m)
    }

    private var filtered: [FilteredEntry] {
        let base = entries.sorted {
            if $0.starred != $1.starred { return $0.starred }
            return $0.createdAt > $1.createdAt
        }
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

                VStack(alignment: .leading, spacing: 2) {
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
                Spacer()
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
                        .font(.system(size: 10))
                        .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                }
                .buttonStyle(.plain)
            }
            .padding(.vertical, 2)
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .searchable(text: $search, placement: .automatic, prompt: "Search")
    }

    private var emptyState: some View {
        VStack(spacing: JotUI.Spacing.s) {
            Spacer()
            Image(systemName: "character.book.closed")
                .font(.system(size: 28))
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

    private var footer: some View {
        HStack {
            Text(feedback ?? "\(entries.count) \(entries.count == 1 ? "word" : "words")")
                .font(JotUI.TypeScale.labelSmall(grad: grad))
                .foregroundStyle(feedback == nil ? JotUI.Colors.onSurfaceVariant : JotUI.Colors.primary)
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

    // MARK: - Actions

    private func add() {
        guard hasTerm else {
            // Only the "heard as" side is filled: say which box the word goes
            // in and put the cursor there, rather than doing nothing.
            showFeedback("Type the correct spelling in the first box")
            focusedField = .term
            return
        }
        // The spelling dictionary decides whether one capitalised word is a
        // name ("Mansour") or an ordinary word ("Apple"); the shape alone
        // cannot, and the user can flip it on the row either way.
        let casing = DictionaryEntry.defaultEnforcesCasing(
            newTerm.trimmingCharacters(in: .whitespacesAndNewlines), isOrdinaryWord: SystemLexicon.isOrdinaryWord
        )
        guard store.add(
            term: newTerm, misspelling: newMisspelling.isEmpty ? nil : newMisspelling, enforceCasing: casing
        ) else {
            let trimmed = newTerm.trimmingCharacters(in: .whitespacesAndNewlines)
            showFeedback(trimmed.count > 60 ? "Keep terms under 60 characters" : "Already in your dictionary")
            return
        }
        newTerm = ""
        newMisspelling = ""
        focusedField = .term
        reload()
    }

    private func reload() {
        entries = store.entries()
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
        panel.nameFieldStringValue = "jot-dictionary.csv"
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
