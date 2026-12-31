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

import XCTest
@testable import JotCore

/// Which service may be sent audio, from the saved choice to the request.
@MainActor
final class ServiceSelectionTests: RetryFixture {
    private let keys = ["transcriptionProvider", "ggufModel", "previousGGUFModel", "tinyASRSelection",
                        "endpointOverride", "modelOverride.openRouter", "microsoftResource"]
    private var saved: [Any?] = []
    private let settings = SettingsStore()

    override func setUp() async throws {
        try await super.setUp()
        saved = keys.map { UserDefaults.standard.object(forKey: $0) }
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
        // Memory answers for every account, so no test reaches the Keychain.
        KeychainStore.resetMemory()
        for account in KeychainStore.Account.allCases { KeychainStore.recordPresence(false, account) }
    }

    override func tearDown() async throws {
        for (key, value) in zip(keys, saved) { UserDefaults.standard.set(value, forKey: key) }
        KeychainStore.resetMemory()
        try await super.tearDown()
    }

    func testAKeyThisBuildCannotReadStillMeansGeminiWasChosen() {
        KeychainStore.recordUnreadable()
        XCTAssertEqual(settings.onboardingProvider, .gemini)
    }

    func testSavedKeyWithABatchOnlyModelAsksForAModelNotAKey() {
        settings.setTranscriptionProvider(.openRouter)
        KeychainStore.recordPresence(true, .openRouter)
        settings.setModelOverride("mistralai/voxtral-mini-transcribe-3-1:batch", for: .openRouter)
        XCTAssertFalse(SetupGap.apiKey.message.contains("API key"), SetupGap.apiKey.message)
        XCTAssertFalse(SetupGap.apiKey.fixTitle.contains("Key"), SetupGap.apiKey.fixTitle)
        KeychainStore.recordPresence(false, .openRouter)
        XCTAssertTrue(SetupGap.apiKey.message.contains("API key"))
    }

    // MARK: - R1. One choice for recording, Retry, recovery and the queue

    func testSavedChoicesStayDistinctAndOnlyAMissingOneAsksAboutTheKey() throws {
        let suite = "ServiceSelectionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for hasKey in [false, true] {
            for marker in [false, true] {
                defaults.set(marker ? "tinyasr" : "previous", forKey: "ggufModel")
                let stored: [Any?] = [nil, "", "future", ["gemini"]]
                    + SettingsStore.TranscriptionProvider.allCases.map(\.rawValue)
                for value in stored {
                    defaults.removeObject(forKey: "transcriptionProvider")
                    if let value { defaults.set(value, forKey: "transcriptionProvider") }
                    var asked = 0
                    func legacyKey() -> Bool { asked += 1; return hasKey }
                    let choice = SettingsStore.serviceChoice(in: defaults, hasLegacyKey: legacyKey())
                    let raw = value as? String
                    let expected: SettingsStore.ServiceChoice = marker
                        ? (raw == "gguf" ? .chosen(.tinyASR) : .unavailable)
                        : value == nil ? (hasKey ? .chosen(.gemini) : .unset)
                        : raw.flatMap(SettingsStore.TranscriptionProvider.init(rawValue:)).map { .chosen($0) } ?? .unavailable
                    XCTAssertEqual(choice, expected, "\(String(describing: value)) marker \(marker) key \(hasKey)")
                    XCTAssertEqual(asked, value == nil && !marker ? 1 : 0)
                }
            }
        }
    }

    private struct Attempt: Equatable {
        var accepted: Bool, folders: Int, captures: Int, calls: Int
        var hint: String?
    }

    /// A press, a crash to recover, a queued row and a click on Retry, all
    /// asking `provider` as the app does.
    private func attempt(
        _ provider: @escaping @Sendable () -> SettingsStore.TranscriptionProvider?
    ) async throws -> Attempt {
        let crash = try makeRow(.recorded), queued = try makeRow(.queuedForRetry, code: "offline")
        let clicked = try makeRow(.failed, code: "manual_retry")
        let before = stub.callCount
        await RecoveryScanner(store: store, transcription: stub, currentProvider: provider).scanAndRecover()
        let queue = RetryQueue(store: store, transcription: stub, isOnline: { true }, currentProvider: provider)
        await queue.drain(trigger: .launch)
        _ = await queue.retrySingle(record(clicked))
        let calls = stub.callCount - before
        for folder in [crash, queued, clicked] {
            XCTAssertTrue(FileLayout.hasAudio(in: folder))
            XCTAssertTrue(store.delete(id: meta(folder).id.uuidString, removeFolder: true))
        }

        var captures = 0
        let coordinator = DictationCoordinator(
            audioFactory: { captures += 1; return DictationCoordinatorTests.FakeCapture() },
            transcription: stub, insertion: DictationCoordinatorTests.FakeInserter(),
            noiseHandlingEnabled: { false }, currentProvider: provider, secureInputActive: { false }
        )
        let accepted = coordinator.handle(.begin)
        let folders = try sessionFolders()
        if accepted {
            XCTAssertEqual(SessionMeta.read(from: try XCTUnwrap(folders.first))?.provider, provider()?.rawValue)
        }
        let hint = coordinator.coachingHint
        coordinator.handle(.cancel)
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        return Attempt(accepted: accepted, folders: folders.count, captures: captures, calls: calls, hint: hint)
    }

    private func sessionFolders() throws -> [URL] {
        let all = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
        return all.filter { $0.lastPathComponent == "meta.json" }.map { $0.deletingLastPathComponent() }
    }

    func testNothingRecordsOrSendsUntilAServiceIsChosen() async throws {
        let refused = Attempt(accepted: false, folders: 0, captures: 0, calls: 0,
                              hint: "Choose a service in Settings → Transcription")
        let fresh = try await attempt(SettingsStore.chosenProvider)
        XCTAssertEqual(fresh, refused)
        XCTAssertEqual(settings.serviceChoice, .unset)
        XCTAssertEqual(settings.selectedProvider, .gemini, "the picker's default is not an error")
        XCTAssertNil(DictationContext.chosenRetrySelection())
        XCTAssertEqual(SetupGap.apiKey.message, refused.hint)

        // Control: the picker's default is what 0.3.5 recorded and sent with.
        let old = try await attempt { SettingsStore().selectedProvider }
        XCTAssertEqual(old, Attempt(accepted: true, folders: 1, captures: 1, calls: 3, hint: nil))

        UserDefaults.standard.set("future", forKey: "transcriptionProvider")
        let unknown = try await attempt(SettingsStore.chosenProvider)
        XCTAssertEqual(unknown, refused)
        XCTAssertEqual(settings.serviceChoice, .unavailable)
        XCTAssertNil(settings.selectedProvider)
    }

    func testAnEarlierGeminiKeyAndAnExplicitChoiceBothStillWork() async throws {
        let works = Attempt(accepted: true, folders: 1, captures: 1, calls: 3, hint: nil)
        KeychainStore.recordPresence(true)
        let legacy = try await attempt(SettingsStore.chosenProvider)
        XCTAssertEqual(legacy, works)
        XCTAssertEqual(DictationContext.chosenRetrySelection()?.provider, .gemini)
        KeychainStore.recordPresence(false)
        settings.setTranscriptionProvider(.parakeet)
        let explicit = try await attempt(SettingsStore.chosenProvider)
        XCTAssertEqual(explicit, works)
    }
}
