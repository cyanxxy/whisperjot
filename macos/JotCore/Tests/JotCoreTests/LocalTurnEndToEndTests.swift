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

/// A saved recording is decoding on this Mac when a new dictation ends. The
/// coordinator, queue, crash recovery, service and History are the shipping
/// ones; `GatedModel` stands in for the native library.
@MainActor
final class LocalTurnEndToEndTests: RetryFixture {
    private enum Entry: CaseIterable { case drain, recovery, retry }

    private let keys = ["transcriptionProvider", "ggufModel", "previousGGUFModel", "spokenLanguages", "dictionaryEntries"]
    private var kept: [String: Any] = [:]
    private var model: GatedModel!
    private var turn: LocalTurn!
    private var service: RoutingTranscriptionService!
    private var queue: RetryQueue!
    private var inserter: DictationCoordinatorTests.FakeInserter!
    private var coordinator: DictationCoordinator!
    private var notices: [String] = []
    private var clockAhead: TimeInterval = 0

    override func setUp() async throws {
        try await super.setUp()
        for key in keys {
            kept[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
        SettingsStore().setTranscriptionProvider(.gguf)
        try reset()
    }

    override func tearDown() async throws {
        for index in await model.calls.indices { await model.finish(index, .cancelled) }
        coordinator = nil
        queue = nil
        for key in keys { UserDefaults.standard.set(kept[key], forKey: key) }
        try await super.tearDown()
    }

    private func reset(admission: LocalTurn.AdmissionClock = .init()) throws {
        model = GatedModel()
        turn = LocalTurn(admission: admission)
        let engine = GatedEngine(turn: turn, model: model)
        service = RoutingTranscriptionService(gemini: stub, others: [.gguf: EngineTranscriptionService(engine: engine)])
        notices = []
        queue = RetryQueue(store: store, transcription: service, isOnline: { true }, audioRetentionDays: { 7 })
        queue.onDrained = { [unowned self] in self.notices.append("drained \($0)") }
        queue.onDrainBlocked = { [unowned self] _, error in self.notices.append("blocked \(error)") }
    }

    /// A row as each entry finds it, already spent one attempt.
    private func savedRow(for entry: Entry) throws -> URL {
        let folder = try makeRow(entry == .recovery ? .transcribing : .queuedForRetry,
                                 code: entry == .recovery ? nil : "local_model")
        var saved = meta(folder)
        saved.provider = SettingsStore.TranscriptionProvider.gguf.rawValue
        if entry == .recovery { saved.runID = UUID() } else {
            saved.retryAttempts = 1
            saved.firstRetryAt = clock.addingTimeInterval(-60)
            saved.lastRetryAt = clock.addingTimeInterval(-60)
        }
        XCTAssertTrue(store.persist(meta: saved, folder: folder))
        return folder
    }

    private func start(_ entry: Entry, _ folder: URL) -> Task<RetryQueue.RetryOutcome?, Never> {
        let row = record(folder)
        let scanner = RecoveryScanner(store: store, transcription: service, audioRetentionDays: { 7 })
        scanner.onRecovered = { [unowned self] in self.notices.append($0) }
        return Task { [queue] in
            switch entry {
            case .drain: await queue!.drain(trigger: .launch)
            case .recovery: await scanner.scanAndRecover()
            case .retry: return await queue!.retrySingle(row)
            }
            return nil
        }
    }

    /// Holds the key, speaks and lets go. Returns once the words are asked for.
    private func dictate() async throws -> URL {
        let microphones = ScriptedMicrophones([.speaking(Speech.samples(seconds: 1))])
        inserter = .init()
        clockAhead = 0
        coordinator = DictationCoordinator(
            audioFactory: { AudioCaptureEngine(makeGraph: { microphones.next() }) },
            transcription: service, insertion: inserter,
            now: { [unowned self] in Date().addingTimeInterval(self.clockAhead) },
            noiseHandlingEnabled: { false }, secureInputActive: { false }
        )
        coordinator.onSessionUpdate = { [store] in store?.upsert(meta: $0, folder: $1) }
        XCTAssertTrue(coordinator.handle(.begin))
        let folder = try XCTUnwrap(coordinator.activeSessionFolder)
        try await eventually("the microphone has played") { microphones.finished }
        // A key press alone leaves background work running.
        let stopped = await model.toldToStop(0)
        XCTAssertFalse(stopped)
        clockAhead = 1
        coordinator.handle(.finalize)
        try await eventually("the saved run is told to stop") { await model.toldToStop(0) }
        return folder
    }

    private func finishDictation(line: UInt = #line) async throws {
        try await eventually("the dictation runs") { await model.names == ["saved", "dictation"] }
        XCTAssertNil(inserter.insertedText, line: line)
        await model.finish(1)
        try await eventually("the dictation ends") { coordinator.state.isTerminal }
        XCTAssertEqual(coordinator.state, .done(.inserted), line: line)
        XCTAssertEqual(inserter.insertedText, "dictation words", line: line)
    }

    func testAnExpiredSavedAdmissionNeverParksBehindAWarmUp() async throws {
        let (ready, opened) = AsyncStream<Void>.makeStream()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let turn = try XCTUnwrap(turn)
        let warming = Task {
            await turn.warmUp {
                opened.finish()
                for await _ in gate {}
            }
        }
        defer { release.finish() }
        for await _ in ready {}
        let engine = GatedEngine(turn: turn, model: model, limit: 0)
        let service = EngineTranscriptionService(engine: engine)
        let queue = RetryQueue(store: store, transcription: service, isOnline: { true })
        let folder = try makeRow(.inserted, transcript: "Keep these words")
        let original = meta(folder)
        var ended = false
        let saved = Task {
            defer { ended = true }
            return await queue.retrySingle(record(folder))
        }
        try await eventually("an admission decision") {
            if ended { return true }
            return await turn.waitingCount > 0
        }
        XCTAssertTrue(ended, "an expired admission must let other services retry")
        if !ended { saved.cancel() }
        let outcome = await saved.value
        XCTAssertEqual(outcome, .localBusy)
        XCTAssertEqual(meta(folder), original)
        release.finish()
        await warming.value
        let names = await model.names
        XCTAssertTrue(names.isEmpty)
    }

    func testStalledAdmissionCoalescesThePassAndLeavesHistoryRetryable() async throws {
        for entry in Entry.allCases {
            try await stalledAdmission(entry, switchService: false)
        }
    }

    func testADifferentProviderCanDrainBeforeTheStalledCallReturns() async throws {
        for entry in Entry.allCases {
            try await stalledAdmission(entry, switchService: true)
        }
    }

    private func stalledAdmission(_ entry: Entry, switchService: Bool) async throws {
        SettingsStore().setTranscriptionProvider(.gguf)
        let time = AdmissionTime()
        try reset(admission: time.clock)
        let model = try XCTUnwrap(model)
        let turn = try XCTUnwrap(turn)
        let warming = Task {
            await turn.warmUp { _ = try? await model.run("warming", until: .now) }
        }
        try await eventually("warm-up holds the model") { await model.names == ["warming"] }
        let folder = try savedRow(for: entry)
        var saved = meta(folder)
        if entry == .retry { saved.errorCode = RecoveryTriage.recoveredCode }
        saved.retryNotBefore = clock.addingTimeInterval(-15)
        XCTAssertTrue(store.persist(meta: saved, folder: folder))
        var expected = meta(folder)
        let audio = try Data(contentsOf: FileLayout.audioCAF(in: folder))
        let other = try savedRow(for: entry == .recovery ? .recovery : .drain)
        var older = meta(other)
        older.startedAt = clock.addingTimeInterval(-900)
        XCTAssertTrue(store.persist(meta: older, folder: other))
        let was = meta(other)
        let generation = queue.connectionGeneration
        var ended = false
        let task = Task { () -> RetryQueue.RetryOutcome? in
            defer { ended = true }
            if entry == .recovery {
                let scanner = RecoveryScanner(store: store, transcription: service, audioRetentionDays: { 7 })
                await scanner.scanAndRecover()
                XCTAssertEqual(scanner.deferredProvider, .gguf)
                await queue.start(excluding: scanner.deferredProvider)
                return nil
            }
            return await start(entry, folder).value
        }
        try await eventually("saved admission armed") { await time.deadlines.count == 1 }
        let remote = try makeRow(.queuedForRetry, code: "offline")
        var remoteRow = meta(remote)
        remoteRow.provider = SettingsStore.TranscriptionProvider.gemini.rawValue
        XCTAssertTrue(store.persist(meta: remoteRow, folder: remote))
        if switchService { SettingsStore().setTranscriptionProvider(.gemini) }
        if entry != .recovery {
            await queue.drain(trigger: .networkRestored)
            await queue.drain(trigger: .transcriptionConfigChanged)
            queue.didPark(older.id, since: generation)
        }
        await time.advance(to: 60, deliver: true)
        try await eventually("the blocked pass ends") { ended }
        let outcome = await task.value
        XCTAssertEqual(outcome, entry == .retry ? .localBusy : nil)
        if entry == .recovery {
            expected.status = .queuedForRetry
            expected.errorCode = "local_busy"
            XCTAssertTrue(meta(other).requiresManualRetry)
        } else {
            XCTAssertEqual(meta(other), was)
        }
        XCTAssertEqual(meta(folder), expected)
        XCTAssertEqual(try Data(contentsOf: FileLayout.audioCAF(in: folder)), audio)
        if switchService {
            try await eventually("the new provider drains") { meta(remote).status == .recovered }
        } else {
            let result = await queue.retrySingle(record(remote), provider: .gemini)
            XCTAssertEqual(result, .recovered)
        }
        let beforeRelease = await model.names
        XCTAssertEqual(beforeRelease, ["warming"])
        let deadlines = await time.deadlines
        XCTAssertEqual(deadlines, [.seconds(60)], "each stalled pass must wait only once")
        await model.finish(0)
        await warming.value
        SettingsStore().setTranscriptionProvider(.gguf)
        let later = start(.drain, folder)
        let count = entry == .drain ? 2 : 1
        for index in 1...count {
            try await eventually("a later trigger retries an eligible row") { await model.calls.count > index }
            await model.finish(index)
        }
        _ = await later.value
        XCTAssertEqual(meta(folder).status, entry == .retry ? .queuedForRetry : .recovered)
        XCTAssertEqual(meta(other).status, entry == .recovery ? .queuedForRetry : .recovered)
        let peak = await model.peak
        XCTAssertEqual(peak, 1)
        XCTAssertTrue(store.deleteAll(removeFolders: true))
    }

    func testTheDictationLandsFirstAndTheRowNeverNotices() async throws {
        for entry in Entry.allCases {
            try reset()
            let folder = try savedRow(for: entry)
            let audio = try Data(contentsOf: FileLayout.audioCAF(in: folder))
            let before = meta(folder)
            let background = start(entry, folder)
            try await eventually("\(entry) runs") { await model.names == ["saved"] }
            let dictated = try await dictate()
            await model.finish(0, .cancelled)
            try await finishDictation()

            try await eventually("\(entry) runs again") { await model.names == ["saved", "dictation", "saved"] }
            XCTAssertEqual(meta(folder), before, "\(entry): giving way touched the row")
            XCTAssertEqual(try store.record(id: before.id.uuidString)?.status, before.status.rawValue)
            XCTAssertEqual(try Data(contentsOf: FileLayout.audioCAF(in: folder)), audio)
            XCTAssertEqual(notices, [], "\(entry): giving way was announced")

            await model.finish(2)
            let outcome = await background.value
            XCTAssertEqual(outcome, entry == .retry ? .recovered : nil)
            XCTAssertEqual(meta(folder).status, .recovered, "\(entry)")
            XCTAssertEqual(meta(folder).rawTranscript, "saved words")
            XCTAssertEqual(meta(dictated).rawTranscript, "dictation words")
            XCTAssertEqual(notices.count, entry == .retry ? 0 : 1)
            let peak = await model.peak
            XCTAssertEqual(peak, 1, "\(entry)")
            XCTAssertTrue(store.deleteAll(removeFolders: true))
        }
    }

    func testARowDeletedWhileItWaitsStaysDeletedAndIsNotDecoded() async throws {
        for entry in Entry.allCases {
            try reset()
            let folder = try savedRow(for: entry)
            let id = meta(folder).id.uuidString
            let background = start(entry, folder)
            try await eventually("\(entry) runs") { await model.names == ["saved"] }
            _ = try await dictate()
            await model.finish(0, .cancelled)
            try await eventually("the dictation runs") { await model.names == ["saved", "dictation"] }
            XCTAssertTrue(store.delete(id: id, removeFolder: true))
            try await finishDictation()

            let outcome = await background.value
            XCTAssertEqual(outcome, entry == .retry ? .deleted : nil)
            let names = await model.names
            XCTAssertEqual(names, ["saved", "dictation"], "\(entry): decoded a deleted recording")
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
            store.reindex()
            XCTAssertNil(try store.record(id: id))
            XCTAssertEqual(notices, [])
            XCTAssertTrue(store.deleteAll(removeFolders: true))
        }
    }

    func testSwitchingServiceWhileItWaitsLeavesTheRowWaiting() async throws {
        for entry in [Entry.drain, .recovery] {
            SettingsStore().setTranscriptionProvider(.gguf)
            try reset()
            let folder = try savedRow(for: entry)
            let before = meta(folder)
            let background = start(entry, folder)
            try await eventually("\(entry) runs") { await model.names == ["saved"] }
            _ = try await dictate()
            await model.finish(0, .cancelled)
            try await eventually("the dictation runs") { await model.names == ["saved", "dictation"] }
            SettingsStore().setTranscriptionProvider(.parakeet)
            try await finishDictation()

            _ = await background.value
            let names = await model.names
            XCTAssertEqual(names, ["saved", "dictation"], "\(entry): loaded a model the user switched away from")
            XCTAssertEqual(meta(folder).status, .queuedForRetry, "\(entry)")
            XCTAssertEqual(meta(folder).retryAttempts, before.retryAttempts)
            if entry == .drain { XCTAssertEqual(meta(folder), before) }
            XCTAssertTrue(FileLayout.hasAudio(in: folder))
            XCTAssertEqual(notices, [])

            // Chosen again, it goes: nothing about giving way used it up.
            SettingsStore().setTranscriptionProvider(.gguf)
            let again = start(.drain, folder)
            try await eventually("the row runs again") { await model.names == ["saved", "dictation", "saved"] }
            await model.finish(2)
            _ = await again.value
            XCTAssertEqual(meta(folder).status, .recovered)
            XCTAssertTrue(store.deleteAll(removeFolders: true))
        }
    }

    /// Retry sends one recording to the service it was pressed for, whatever is
    /// chosen while it waits.
    func testAManualRetryKeepsItsServiceAcrossASwitch() async throws {
        let folder = try savedRow(for: .retry)
        let background = start(.retry, folder)
        try await eventually("the retry runs") { await model.names == ["saved"] }
        _ = try await dictate()
        await model.finish(0, .cancelled)
        try await eventually("the dictation runs") { await model.names == ["saved", "dictation"] }
        SettingsStore().setTranscriptionProvider(.parakeet)
        try await finishDictation()
        try await eventually("the retry runs again") { await model.names == ["saved", "dictation", "saved"] }
        await model.finish(2)
        let outcome = await background.value
        XCTAssertEqual(outcome, .recovered)
    }
}
