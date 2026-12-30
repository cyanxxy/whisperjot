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

import JotCore
import SwiftUI

/// The same picker in Settings (live selection) and onboarding (draft).
/// tinyasr.h v10 and SwiftUI Picker, checked 2026-12-30. A language can
/// occur in several packs, and a bare prefix can mean a different script.
struct TinyASRSetup: View {
    let selection: TinyASRSelection?
    var onboarding = false
    let choose: (TinyASRSelection) -> Void

    private let downloads = ModelDownloads.shared

    private static let choices = TinyASRCatalog.packs.flatMap { pack in
        pack.languages.compactMap { TinyASRSelection(packID: pack.id, language: $0) }
    }.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }

    private static let repeatedLanguages = Set(
        Dictionary(grouping: choices, by: \.language).filter { $0.value.count > 1 }.keys
    )

    private var choice: Binding<String?> {
        Binding(
            get: { selection?.modelID },
            set: { value in
                guard let selected = Self.choices.first(where: { $0.modelID == value }) else { return }
                choose(selected)
            }
        )
    }

    var body: some View {
        let _ = ObservableSettings.shared.revision
        let others = TinyASRCatalog.packs.filter { $0.id != selection?.packID }
        let installed = others.filter { !downloads.isRunning(.tinyASR($0.id)) && TinyASRCatalog.isInstalled($0) }
        Picker("Language and pack", selection: choice) {
            if selection == nil { Text("Choose a language").tag(String?.none) }
            ForEach(Self.choices, id: \.modelID) { option in
                let suffix = Self.repeatedLanguages.contains(option.language) ? " · \(option.packID)" : ""
                Text(option.displayName + suffix).tag(String?.some(option.modelID))
            }
        }
        .disabled(!TinyASRRuntime.isAvailable)
        .accessibilityHint("Choose one language, including its script or dialect, and the pack to use for dictation.")
        if !TinyASRRuntime.isAvailable {
            CaptionText("This build can’t run TinyASR. Choose another service or install a build with TinyASR support.", isError: true)
        } else if selection == nil, ObservableSettings.shared.selectedProvider == .tinyASR {
            CaptionText("TinyASR has no valid language and pack. Choose one above to resume dictation.", isError: true)
        } else if selection == nil {
            CaptionText("Choose one language and pack to use TinyASR. It can’t detect the language automatically.")
        }
        if let pack = selection?.pack {
            TinyASRPackRow(pack: pack, showDownload: !onboarding).id(pack.id)
        }
        ForEach(others.filter { downloads.isRunning(.tinyASR($0.id)) }) { pack in
            TinyASRPackRow(pack: pack)
        }
        if !installed.isEmpty {
            DisclosureGroup("Other installed packs (\(installed.count))") {
                ForEach(installed) { pack in TinyASRPackRow(pack: pack) }
            }
        }
    }

    static func download(_ pack: TinyASRCatalog.Pack) {
        ModelDownloads.shared.start(.tinyASR(pack.id)) {
            try await TinyASRInstaller.shared.install(pack, progress: $0)
        }
    }
}

private struct TinyASRPackRow: View {
    let pack: TinyASRCatalog.Pack
    var showDownload = false
    private let downloads = ModelDownloads.shared
    private var item: ModelDownloads.Item { .tinyASR(pack.id) }
    private var remaining: String {
        ByteCountFormatter.string(fromByteCount: pack.downloadBytes, countStyle: .file)
    }
    @State private var removing = false
    @State private var removalFailed = false

    var body: some View {
        let _ = ObservableSettings.shared.revision
        if downloads.isRunning(item) {
            let progress = downloads.progress(item)
            HStack(spacing: JotUI.Spacing.s) {
                ProgressView(value: progress) { Text("\(pack.id) · \(remaining) remaining") }
                    .progressViewStyle(.linear)
                if let progress {
                    Text(progress.formatted(.percent.precision(.fractionLength(0))))
                        .jotFont(.labelSmall)
                        .monospacedDigit()
                }
                Button("Cancel") { downloads.cancel(item) }
                    .accessibilityLabel("Cancel download of \(pack.id)")
            }
        } else if TinyASRCatalog.isInstalled(pack) {
            HStack(spacing: JotUI.Spacing.s) {
                Label("\(pack.id) on this Mac", systemImage: "checkmark.circle.fill")
                    .jotFont(.label)
                    .foregroundStyle(JotUI.Colors.success)
                Spacer()
                ConfirmedButton(
                    title: "Remove…", question: "Remove the \(pack.id) pack?",
                    consequence: "You’ll need to download it again to dictate in any of its languages.",
                    confirmTitle: "Remove Pack", action: remove
                )
                .disabled(removing)
                .accessibilityLabel("Remove \(pack.id) pack")
            }
        } else if TinyASRRuntime.isAvailable {
            let failed = downloads.failure(item) != nil
            HStack(spacing: JotUI.Spacing.s) {
                CaptionText("\(pack.id) · \(remaining) to download from Hugging Face")
                if showDownload {
                    Spacer()
                    Button(failed ? "Retry" : "Download") { TinyASRSetup.download(pack) }
                }
            }
            if failed {
                CaptionText("Couldn’t install \(pack.id). Check your connection and free space, then try again.", isError: true)
            }
        }
        if removalFailed { CaptionText("Couldn’t remove \(pack.id). Try again.", isError: true) }
    }

    private func remove() {
        removing = true
        removalFailed = false
        Task {
            defer { removing = false }
            do {
                try await TinyASRInstaller.shared.remove(pack)
            } catch {
                removalFailed = true
            }
        }
    }
}
