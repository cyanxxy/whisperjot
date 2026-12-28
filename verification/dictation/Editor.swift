// Copyright 2026 Mansour Damanpak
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

import Foundation

public enum Fixture {
    static let suite = "editor-\(UUID().uuidString)"
    public static var defaults: UserDefaults {
        guard let defaults = UserDefaults(suiteName: suite) else { preconditionFailure("Missing fixture suite") }
        return defaults
    }
}

enum ScreenVocabulary { static let maxTerms = 30 }
enum SystemLexicon { static func isOrdinaryWord(_ word: String) -> Bool { true } }

@main @MainActor
final class Editor {
    /* bindings */

    private func showFeedback(_ message: String) { feedback = message }

    static func main() {
        defer { Fixture.defaults.removePersistentDomain(forName: Fixture.suite) }
        let limit = String(repeating: "x", count: 60)
        let terms = [" ", " taken ", limit + "x", limit, " A ", " iPhone ", "Café", "دریا"]
        var count = 0
        for term in terms {
            for alias in ["", "  ", term.uppercased(), "two\nlines", limit + "x", " heard as "] {
                for origin: DictionaryEntry.Source? in [nil, .auto, .manual, .csv] {
                    let page = Editor()
                    page.check(term, alias, origin)
                    count += 1
                }
            }
        }
        print("PASS Mac Dictionary editor: \(count) add/edit, draft, search and row action cases")
    }

    private func check(_ input: String, _ alias: String, _ origin: DictionaryEntry.Source?) {
        let term = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let trace = "\(input.debugDescription) / \(alias.debugDescription) / \(String(describing: origin))"
        let taken = DictionaryEntry(term: "Taken")
        let prior = DictionaryEntry(term: "Before", misspelling: "prior", source: origin ?? .manual,
                                    enforceCasing: false)
        store.save(origin == nil ? [taken] : [taken, prior])
        reload()
        if origin != nil {
            star(prior)
            toggle(prior)
            precondition(filtered.first?.id == prior.id && filtered.first?.enforcesCasing == true, trace)
            edit(prior)
            precondition(editTerm == "Before" && editMisspelling == "prior" && editingID == prior.id, trace)
            editTerm = input
            editMisspelling = alias
        } else {
            newTerm = input
            newMisspelling = alias
        }
        let before = store.entries()
        if origin != nil { saveEdit(for: prior) } else { add() }
        precondition(entries == store.entries(), trace)
        if term.isEmpty || term == "taken" || term.count > 60 {
            precondition(entries == before, trace)
            let reason = term.isEmpty ? (origin == nil ? "first box" : "empty") : term == "taken" ? "Already" : "60"
            precondition(feedback?.contains(reason) == true, trace)
            if origin != nil {
                precondition(editingID == prior.id && editTerm == input && editMisspelling == alias, trace)
                remove(prior)
                precondition(editingID == nil && editTerm.isEmpty && editMisspelling.isEmpty, trace)
                precondition(declined.contains("before") == (origin == .auto), trace)
                learningStore.reset()
            } else {
                precondition(newTerm == input && newMisspelling == alias, trace)
            }
            return
        }
        precondition(entries.count == 2 && entries.first == before.first, trace)
        guard let saved = entries.last else { preconditionFailure(trace) }
        precondition(saved.term == term && saved.source == (origin == .csv ? .csv : .manual), trace)
        precondition(editingID == nil && editTerm.isEmpty && editMisspelling.isEmpty, trace)
        precondition(newTerm.isEmpty && newMisspelling.isEmpty, trace)
        if origin != nil {
            precondition(saved.id == prior.id && saved.starred && saved.casingIsChosen && saved.enforcesCasing, trace)
        }
        let valid = alias == " heard as "
        precondition(saved.misspelling == (valid ? "heard as" : nil), trace)
        let warning = !valid && !alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        precondition(warning ? feedback?.contains("ignored") == true : feedback == nil, trace)
        search = "HEARD"
        precondition(filtered.map(\.id) == (valid ? [saved.id] : []), trace)
        let next = ReplacementEngine.apply(store.replacementRules(), to: "heard as")
        precondition(next == (valid ? term : "heard as"), trace)
        edit(saved)
        editTerm = "unsaved"
        cancelEdit()
        precondition(editingID == nil && store.entries() == entries, trace)
        remove(saved)
        precondition(entries == [taken] && declined.isEmpty, trace)
    }
}
