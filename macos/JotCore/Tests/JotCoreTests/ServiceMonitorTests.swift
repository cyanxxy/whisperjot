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

import Combine
import XCTest
@testable import JotCore

/// What a settings change does to the menu, the held error and the queue.
@MainActor
final class ServiceMonitorTests: RetryFixture {
    typealias Provider = SettingsStore.TranscriptionProvider

    /// Scripted settings, and macOS's answers about a language held until asked for.
    @MainActor
    private final class World {
        var provider: Provider? = .gemini
        var configuration: [Provider: String] = [:]
        var versions: [Provider: UUID] = [:]
        var usable = Set(Provider.allCases)
        var language = Locale(identifier: "en-US")
        var problem: DictationFailure?
        var drains: [RetryQueue.DrainTrigger] = []
        var answers: [(locale: Locale, reply: CheckedContinuation<Bool, Never>)] = []
        private(set) var monitor: ServiceMonitor!

        init(_ provider: Provider?) {
            self.provider = provider
            monitor = ServiceMonitor(sources: .init(
                provider: { [unowned self] in self.provider },
                configuration: { [unowned self] in self.configuration[$0] ?? "" },
                credentialVersion: { [unowned self] in self.versions[$0] },
                canTranscribe: { [unowned self] in self.usable.contains($0) && $1 },
                language: { [unowned self] in self.language },
                languageReady: { [unowned self] locale in await self.ask(locale) }
            ))
            // Wired as DictationController does.
            monitor.onLanguageChecked = { [unowned self] in
                self.take(self.monitor.languageChecked(problem: &self.problem))
            }
        }

        private func ask(_ locale: Locale) async -> Bool {
            await withCheckedContinuation { answers.append((locale, $0)) }
        }

        @discardableResult
        func change(_ key: String, account: KeychainStore.Account? = nil) -> ServiceMonitor.Reaction {
            let reaction = monitor.settingChanged(key, account: account?.rawValue, problem: &problem)
            take(reaction)
            return reaction
        }

        private func take(_ reaction: ServiceMonitor.Reaction) {
            if let drain = reaction.drain { drains.append(drain) }
        }

        func asked(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
            for _ in 0..<1000 where answers.count < count { await Task.yield() }
            XCTAssertEqual(answers.count, count, file: file, line: line)
        }

        func answer(_ index: Int, _ ready: Bool) async {
            answers[index].reply.resume(returning: ready)
            for _ in 0..<50 { await Task.yield() }
        }
    }

    /// Every notification that names one service.
    private static let related: [(key: String, account: KeychainStore.Account?, provider: Provider)] =
        Provider.allCases.compactMap { provider in provider.keychainAccount.map { ("apiKey", $0, provider) } }
        + [Provider.meta, .microsoft, .elevenLabs, .openAI, .xai, .openRouter]
            .map { (SettingsStore.modelOverrideKey($0), nil, $0) }
        + [("microsoftResource", nil, .microsoft), ("microsoftResourceReady", nil, .microsoft),
           ("endpointOverride", nil, .gemini), ("transcribeModelOverride", nil, .gemini),
           ("parakeetVariant", nil, .parakeet), ("parakeetModel", nil, .parakeet), ("ggufModel", nil, .gguf),
           ("tinyASRSelection", nil, .tinyASR), ("tinyASRPackInstalled", nil, .tinyASR),
           ("tinyASRPackRemoved", nil, .tinyASR)]

    func testOnlyAFixForTheChosenServiceClearsItsErrorAndDrainsOnce() {
        for chosen in Provider.allCases where chosen != .appleSpeech {
            for (key, account, provider) in Self.related {
                for problem in [DictationFailure.auth, .modelAccess] {
                    let world = World(chosen)
                    world.problem = problem
                    world.configuration[provider] = "changed"
                    let reaction = world.change(key, account: account)
                    let label = "\(key) \(provider) while \(chosen) holds \(problem)"
                    guard provider == chosen else {
                        XCTAssertEqual(reaction, .init(), label)
                        XCTAssertEqual(world.problem, problem, label)
                        XCTAssertEqual(world.drains, [], label)
                        continue
                    }
                    let credential = account != nil || key.hasPrefix("microsoftResource")
                    let canResume = credential || problem == .modelAccess
                    XCTAssertEqual(world.drains, canResume ? [credential ? .apiKeyChanged : .transcriptionConfigChanged] : [], label)
                    XCTAssertEqual(world.problem, credential || problem == .modelAccess ? nil : problem, label)
                }
            }
        }
    }

    func testVocabularyAndUnusedVariantsFixNothingEvenForParakeet() {
        let world = World(.parakeet)
        world.problem = .modelAccess
        XCTAssertEqual(world.change("parakeetVocabulary"), .init(prewarmsLocalModels: true))
        // Removing the variant that isn't chosen leaves this one as it was.
        world.change("parakeetModel")
        XCTAssertEqual(world.problem, .modelAccess)
        XCTAssertEqual(world.drains, [])
        world.usable.remove(.parakeet)
        world.change("parakeetModel")
        XCTAssertFalse(world.monitor.isReady)
        world.usable.insert(.parakeet)
        world.change("parakeetModel")
        XCTAssertNil(world.problem)
        XCTAssertEqual(world.drains, [.transcriptionConfigChanged])
    }

    func testAKeySavedOverABatchOnlyModelIsOwedUntilTheModelIsFixed() {
        let world = World(.openRouter)
        world.usable.remove(.openRouter)
        world.problem = .auth
        world.change("apiKey", account: .openRouter)
        XCTAssertFalse(world.monitor.isReady)
        XCTAssertEqual(world.problem, .auth)
        XCTAssertEqual(world.drains, [])
        world.usable.insert(.openRouter)
        world.configuration[.openRouter] = "vendor/synchronous"
        world.change(SettingsStore.modelOverrideKey(.openRouter))
        XCTAssertNil(world.problem)
        XCTAssertEqual(world.drains, [.apiKeyChanged], "rows refused for the old key wait for a key change")
    }

    func testSwitchingAwayAndBackIsNotAFix() {
        let world = World(.gemini)
        world.problem = .auth
        world.provider = .openAI
        world.change("transcriptionProvider")
        XCTAssertNil(world.problem, "OpenAI refused nothing")
        XCTAssertEqual(world.drains, [.transcriptionConfigChanged])
        world.provider = .gemini
        world.change("transcriptionProvider")
        XCTAssertEqual(world.problem, .auth)
        XCTAssertEqual(world.drains, [.transcriptionConfigChanged], "a switch alone cannot clear an auth wall")
        // A key replaced while another service was chosen counts on return.
        world.provider = .openAI
        world.change("transcriptionProvider")
        world.change("apiKey", account: .gemini)
        world.provider = .gemini
        world.change("transcriptionProvider")
        XCTAssertNil(world.problem)
        XCTAssertEqual(world.drains.last, .apiKeyChanged)
    }

    func testSetupPostsKeyThenServiceButDrainsOnce() {
        let world = World(nil)
        world.provider = .microsoft // both writes land before either notification
        world.change("microsoftResourceReady")
        world.change("transcriptionProvider")
        XCTAssertEqual(world.drains, [.apiKeyChanged])
    }

    // MARK: - Service replies

    private actor DelayedReply: TranscriptionServicing {
        private let (answer, release) = AsyncStream<Void>.makeStream()
        private let failure: TranscriptionError?
        private(set) var target: ServiceRequest?
        private(set) var calls = 0

        init(failure: TranscriptionError? = nil) { self.failure = failure }
        func resume() { release.finish() }

        func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
            target = context.serviceRequest
            calls += 1
            for await _ in answer { break }
            if let failure { throw failure }
            return TranscriptionResult(rawTranscript: "test", cleanedTranscript: "Test.", modelID: "test")
        }
    }

    private func synchronize(_ world: World, _ service: DelayedReply) async throws -> ServiceRequest {
        let deadline = ContinuousClock.now + .seconds(3)
        while await service.target == nil && ContinuousClock.now < deadline { await Task.yield() }
        let target = await service.target
        let actual = try XCTUnwrap(target)
        world.configuration[actual.provider] = actual.configuration
        world.versions[actual.provider] = actual.credentialVersion
        return actual
    }

    func testLateForegroundReplyBelongsToTheServiceThatHandledIt() async throws {
        for failure: TranscriptionError? in [.auth, .modelUnavailable(model: "test", detail: nil), nil] {
            let world = World(.gemini)
            let service = DelayedReply(failure: failure)
            let audio = DictationCoordinatorTests.FakeCapture()
            let coordinator = DictationCoordinator(
                audioFactory: { audio }, transcription: service, insertion: DictationCoordinatorTests.FakeInserter(),
                noiseHandlingEnabled: { false }, currentProvider: { world.provider }, secureInputActive: { false }
            )
            var replies = [ServiceRequest]()
            coordinator.onServiceReply = { request, reply in
                replies.append(request)
                world.monitor.record(reply, for: request, problem: &world.problem)
            }
            var announced: [Provider?] = []
            let state = coordinator.$state
                .map { [weak coordinator] in ($0, coordinator?.activeProvider) }
                .sink { if $0.0.isTerminal { announced.append($0.1) } }
            defer { state.cancel() }
            XCTAssertTrue(coordinator.handle(.begin))
            let deadline = ContinuousClock.now + .seconds(5)
            while !audio.started && ContinuousClock.now < deadline { await Task.yield() }
            XCTAssertTrue(audio.started)
            coordinator.handle(.finalize)
            let original = try await synchronize(world, service)
            XCTAssertEqual(original.provider, .gemini)
            world.provider = .parakeet
            world.change("transcriptionProvider")
            if failure == nil { world.problem = .modelAccess }
            let visible = world.problem
            let drains = world.drains
            await service.resume()
            while !coordinator.state.isTerminal && ContinuousClock.now < deadline { await Task.yield() }
            XCTAssertTrue(coordinator.state.isTerminal)
            XCTAssertEqual(replies, [original])
            XCTAssertEqual(announced, [.gemini])
            XCTAssertEqual(world.problem, visible)
            XCTAssertEqual(world.drains, drains)
            world.provider = .gemini
            XCTAssertEqual(world.monitor.visibleProblem(world.problem), failure?.failure,
                           "the choice can change before its notification runs")
            let reaction = world.change("transcriptionProvider")
            XCTAssertEqual(world.problem, failure?.failure)
            XCTAssertEqual(reaction.drain, failure == nil ? .transcriptionConfigChanged : nil)
        }
    }

    func testSuccessfulRetryDoesNotClearAnotherServicesRefusal() async throws {
        for manual in [false, true] {
            let world = World(.openAI)
            world.problem = .auth
            world.provider = .gemini
            world.change("transcriptionProvider")
            let service = DelayedReply()
            let queue = RetryQueue(store: store, transcription: service, isOnline: { true },
                                   audioRetentionDays: { 0 }, currentProvider: { world.provider })
            var replies = [ServiceRequest]()
            queue.onServiceReply = { target, reply in
                replies.append(target)
                XCTAssertEqual(reply, .words)
                world.monitor.record(reply, for: target, problem: &world.problem)
            }
            let row = record(try makeRow(.queuedForRetry, code: "offline"))
            let work = Task {
                if manual {
                    let result = await queue.retrySingle(row)
                    XCTAssertEqual(result, .recovered)
                } else {
                    await queue.drain(trigger: .networkRestored)
                }
            }
            let original = try await synchronize(world, service)
            XCTAssertEqual(original.provider, .gemini)
            world.provider = .openAI
            XCTAssertNil(world.change("transcriptionProvider").drain)
            XCTAssertEqual(world.problem, .auth)
            let before = world.drains
            await service.resume()
            await work.value
            XCTAssertEqual(replies, [original])
            XCTAssertEqual(world.problem, .auth)
            XCTAssertEqual(world.drains, before)
            XCTAssertEqual(try store.record(id: row.id)?.displayText, "Test.")
        }
    }

    private func connect(_ queue: RetryQueue, to world: World) {
        queue.onServiceReply = { target, reply in
            world.monitor.record(reply, for: target, problem: &world.problem)
        }
        queue.mayRetryAutomatically = { world.monitor.permitsAutomaticRetry(for: $0, held: world.problem) }
    }

    func testOnlyCredentialAndModelFailuresAreEvidence() {
        let failures: [TranscriptionError] = [
            .offline, .timeout, .accountAction, .rateLimitedDaily, .rateLimitedTransient,
            .retryAfter(clock), .openRouterLimit(.credits, reset: nil), .localModel("fixture"),
            .network("fixture"), .noSpeech, .emptyTranscript, .untranscribedSpeech,
            .retryManually, .badRequest("fixture"), .safetyBlocked
        ]
        for error in failures { XCTAssertNil(ServiceReply(rejection: error), "\(error)") }
        XCTAssertEqual(ServiceReply(rejection: TranscriptionError.auth), .auth)
        XCTAssertEqual(ServiceReply(rejection: TranscriptionError.modelUnavailable(model: "fixture", detail: nil)), .modelAccess)
    }

    private enum Source: CaseIterable { case queue, manual, recovery }
    private enum Change: CaseIterable { case provider, key, model }

    func testRefusalWhileSwitchingOrReplacingARequest() async throws {
        for source in Source.allCases {
            for change in Change.allCases {
                for failure in [TranscriptionError.auth, .modelUnavailable(model: "test", detail: nil)] {
                    try await deliverRefusal(source: source, change: change, failure: failure)
                }
            }
        }
    }

    private func deliverRefusal(source: Source, change: Change, failure: TranscriptionError) async throws {
        let world = World(.gemini)
        let service = DelayedReply(failure: failure)
        let queue = RetryQueue(store: store, transcription: service, isOnline: { true },
                               audioRetentionDays: { 0 }, currentProvider: { world.provider })
        connect(queue, to: world)
        let scanner = RecoveryScanner(store: store, transcription: service, audioRetentionDays: { 0 },
                                      currentProvider: { world.provider })
        scanner.onServiceReply = queue.onServiceReply
        var notices = [Provider]()
        queue.onDrainBlocked = { request, _ in
            if world.monitor.isCurrent(request) { notices.append(request.provider) }
        }
        let folder = try makeRow(source == .recovery ? .recorded : .queuedForRetry)
        let row = record(folder)
        defer { XCTAssertTrue(store.delete(id: row.id, removeFolder: true)) }
        let work = Task {
            switch source {
            case .queue: await queue.drain(trigger: .networkRestored)
            case .manual: _ = await queue.retrySingle(row)
            case .recovery: await scanner.scanAndRecover()
            }
        }
        let request = try await synchronize(world, service)
        XCTAssertEqual(request.provider, .gemini)
        switch change {
        case .provider:
            world.provider = .openAI
            world.change("transcriptionProvider")
        case .key: world.versions[.gemini] = UUID()
        case .model: world.configuration[.gemini] = "changed"
        }
        let other: DictationFailure = failure == .auth ? .modelAccess : .auth
        world.problem = other
        let drains = world.drains
        await service.resume()
        await work.value
        XCTAssertEqual(world.problem, other)
        XCTAssertEqual(world.drains, drains)
        let showsNotice = source == .queue || (source == .manual && failure == .auth)
        XCTAssertEqual(notices, change == .provider && showsNotice ? [.gemini] : [])
        if change == .provider {
            world.provider = .gemini
            XCTAssertNil(world.change("transcriptionProvider").drain)
            XCTAssertEqual(world.problem, failure.failure)
        }
    }

    func testRefusalAlsoStopsATriggerAlreadyWaitingForTheQueue() async throws {
        let world = World(.gemini)
        let service = DelayedReply(failure: .auth)
        let queue = RetryQueue(store: store, transcription: service, isOnline: { true },
                               audioRetentionDays: { 0 }, currentProvider: { world.provider })
        connect(queue, to: world)
        _ = try makeRow(.queuedForRetry, code: "offline")
        let work = Task { await queue.drain(trigger: .launch) }
        _ = try await synchronize(world, service)
        await queue.drain(trigger: .transcriptionConfigChanged)
        await service.resume()
        await work.value
        let calls = await service.calls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(world.problem, .auth)
    }

    func testOneTimeRefusalHoldsTheDiagnosisWithoutGrantingAnAutomaticRetry() async throws {
        for failure in [TranscriptionError.auth, .modelUnavailable(model: "test", detail: nil)] {
            let world = World(.gemini)
            var context = DictationContext()
            context.select(.gemini)
            let target = try XCTUnwrap(context.serviceRequest)
            world.configuration[.gemini] = target.configuration
            world.versions[.gemini] = target.credentialVersion
            let requests = ScriptedTranscription(fallback: { _ in throw failure })
            let queue = RetryQueue(store: store, transcription: requests, isOnline: { true },
                                   audioRetentionDays: { 0 }, currentProvider: { world.provider })
            connect(queue, to: world)
            queue.onDrainBlocked = { _, _ in XCTFail("one-time attempts cannot issue a queue notice") }
            let folder = try makeRow(.failed, code: "manual_retry")
            let before = meta(folder)
            let outcome = await queue.retrySingle(record(folder))
            XCTAssertEqual(outcome, .manualRetryRequired)
            XCTAssertEqual(world.problem, failure.failure)
            XCTAssertEqual(meta(folder), before)
            world.change("apiKey", account: .gemini)
            await queue.drain(trigger: .apiKeyChanged)
            XCTAssertEqual(requests.callCount, 1)
            XCTAssertEqual(meta(folder), before)
        }
    }

    func testRecoveryRefusalPreventsASecondLaunchRequest() async throws {
        for failure in [TranscriptionError.auth, .modelUnavailable(model: "fixture", detail: nil)] {
            let world = World(.gemini)
            var context = DictationContext()
            context.select(.gemini)
            let target = try XCTUnwrap(context.serviceRequest)
            world.configuration[.gemini] = target.configuration
            world.versions[.gemini] = target.credentialVersion
            let folder = try makeRow(.recorded)
            var item = meta(folder)
            item.bind(to: context)
            XCTAssertTrue(store.persist(meta: item, folder: folder))
            let requests = ScriptedTranscription(fallback: { _ in throw failure })
            let scanner = RecoveryScanner(store: store, transcription: requests, audioRetentionDays: { 0 },
                                          currentProvider: { world.provider })
            let queue = RetryQueue(store: store, transcription: requests, isOnline: { true },
                                   audioRetentionDays: { 0 }, currentProvider: { world.provider })
            connect(queue, to: world)
            scanner.onServiceReply = queue.onServiceReply
            await scanner.scanAndRecover()
            XCTAssertEqual(requests.callCount, 1)
            XCTAssertEqual(world.problem, failure.failure)
            await queue.drain(trigger: .launch)
            XCTAssertEqual(requests.callCount, 1, "the owner already learned that this setup is blocked")
            world.provider = .parakeet
            world.change("transcriptionProvider")
            world.provider = .gemini
            XCTAssertNil(world.change("transcriptionProvider").drain)
            XCTAssertEqual(world.problem, failure.failure)
            requests.answerAll { _ in .init(rawTranscript: "test", cleanedTranscript: "Test.", modelID: "test") }
            let manual = await queue.retrySingle(record(folder))
            XCTAssertEqual(manual, .recovered)
            XCTAssertNil(world.problem)
            XCTAssertEqual(requests.callCount, 2)
        }
    }

    func testRetryDiscoversItsOwnWallAndSwitchingBackCannotResend() async throws {
        for failure in [TranscriptionError.auth, .modelUnavailable(model: "fixture", detail: nil)] {
            for trigger: RetryQueue.DrainTrigger? in [.launch, .networkRestored, nil] {
                let world = World(.gemini)
                var context = DictationContext()
                context.select(.gemini)
                let target = try XCTUnwrap(context.serviceRequest)
                world.configuration[.gemini] = target.configuration
                world.versions[.gemini] = target.credentialVersion
                let folder = try makeRow(.queuedForRetry, code: "offline")
                var item = meta(folder)
                item.bind(to: context)
                XCTAssertTrue(store.persist(meta: item, folder: folder))
                let requests = ScriptedTranscription(fallback: { _ in throw failure })
                let queue = RetryQueue(store: store, transcription: requests, isOnline: { true },
                                       audioRetentionDays: { 0 }, currentProvider: { world.provider })
                connect(queue, to: world)
                var notices: [TranscriptionError] = []
                queue.onDrainBlocked = { sent, error in
                    XCTAssertEqual(sent, target)
                    notices.append(error)
                }
                func apply(_ reaction: ServiceMonitor.Reaction) async {
                    if let trigger = reaction.drain { await queue.drain(trigger: trigger) }
                }
                if let trigger { await queue.drain(trigger: trigger) }
                else { _ = await queue.retrySingle(record(folder)) }
                XCTAssertEqual(requests.callCount, 1)
                XCTAssertEqual(world.problem, failure.failure, "the first refusal was a retry")
                XCTAssertEqual(notices, trigger == nil && failure != .auth ? [] : [failure])
                world.provider = .parakeet
                await apply(world.change("transcriptionProvider"))
                XCTAssertNil(world.problem)
                world.provider = .gemini
                await apply(world.change("transcriptionProvider"))
                XCTAssertEqual(world.problem, failure.failure)
                XCTAssertEqual(requests.callCount, 1, "an unchanged service was asked again")
                await queue.drain(trigger: .transcriptionConfigChanged)
                XCTAssertEqual(requests.callCount, 1, "a trigger queued before refusal must check the service again")
                if failure == .auth {
                    world.configuration[.gemini] = "different model"
                    XCTAssertNil(world.change("transcribeModelOverride").drain)
                    XCTAssertEqual(world.problem, .auth)
                    world.configuration[.gemini] = target.configuration
                }
                requests.answerAll { _ in .init(rawTranscript: "test", cleanedTranscript: "Test.", modelID: "test") }
                if trigger == nil {
                    let result = await queue.retrySingle(record(folder))
                    XCTAssertEqual(result, .recovered)
                } else if failure == .auth {
                    await apply(world.change("apiKey", account: .gemini))
                } else {
                    world.configuration[.gemini] = "fixed"
                    await apply(world.change("transcribeModelOverride"))
                }
                XCTAssertEqual(requests.callCount, 2)
                XCTAssertNil(world.problem)
                XCTAssertEqual(meta(folder).status, .recovered)
            }
        }
    }

    func testOnlyARealRepairRetriesAnUnchangedBrokenService() async throws {
        for failure in [DictationFailure.auth, .modelAccess] {
            let world = World(.gemini)
            world.problem = failure
            let folder = try makeRow(failure == .auth ? .queuedForRetry : .failed, code: failure == .auth ? "offline" : "model")
            var item = meta(folder)
            item.provider = Provider.gemini.rawValue
            XCTAssertTrue(store.persist(meta: item, folder: folder))
            let requests = ScriptedTranscription()
            let queue = RetryQueue(store: store, transcription: requests, isOnline: { true },
                                   audioRetentionDays: { 0 }, currentProvider: { world.provider })
            func apply(_ reaction: ServiceMonitor.Reaction) async {
                if let trigger = reaction.drain { await queue.drain(trigger: trigger) }
            }
            world.provider = .parakeet
            await apply(world.change("transcriptionProvider"))
            XCTAssertEqual(world.drains, [.transcriptionConfigChanged], "the healthy service still checks its rows")
            world.provider = .gemini
            await apply(world.change("transcriptionProvider"))
            XCTAssertEqual(world.problem, failure)
            XCTAssertEqual(requests.callCount, 0)
            XCTAssertNil(meta(folder).rawTranscript)
            if failure == .auth {
                await apply(world.change("apiKey", account: .gemini))
            } else {
                world.configuration[.gemini] = "working model"
                await apply(world.change("transcribeModelOverride"))
            }
            XCTAssertNil(world.problem)
            XCTAssertEqual(requests.callCount, 1)
            XCTAssertEqual(meta(folder).status, .recovered)
        }
    }

    func testAReplacedKeyCannotReviveOrClearAnOldRequestDiagnosis() throws {
        KeychainStore.resetMemory()
        defer { KeychainStore.resetMemory() }
        let world = World(.gemini)
        KeychainStore.remember(key: "first-fixture", .gemini)
        var context = DictationContext()
        context.select(.gemini)
        let old = try XCTUnwrap(context.serviceRequest)
        KeychainStore.remember(key: "second-fixture", .gemini)
        context.select(.gemini)
        let replacement = try XCTUnwrap(context.serviceRequest)
        XCTAssertNotEqual(old.credentialVersion, replacement.credentialVersion)
        world.configuration[.gemini] = replacement.configuration
        world.versions[.gemini] = replacement.credentialVersion
        XCTAssertFalse(world.monitor.record(.auth, for: old, problem: &world.problem))
        XCTAssertNil(world.problem)
        XCTAssertTrue(world.monitor.record(.auth, for: replacement, problem: &world.problem))
        XCTAssertFalse(world.monitor.record(.words, for: old, problem: &world.problem))
        XCTAssertEqual(world.problem, .auth)
        XCTAssertTrue(world.monitor.record(.words, for: replacement, problem: &world.problem))
        XCTAssertNil(world.problem)
    }

    func testReplyCanArriveBeforeTheQueuedSelectionNotification() {
        let world = World(.gemini)
        let request = ServiceRequest(provider: .gemini, configuration: "", credentialVersion: nil)
        world.provider = .openAI
        XCTAssertFalse(world.monitor.record(.auth, for: request, problem: &world.problem))
        XCTAssertNil(world.monitor.visibleProblem(world.problem))
        world.change("transcriptionProvider")
        XCTAssertNil(world.problem)
        world.provider = .gemini
        XCTAssertEqual(world.monitor.visibleProblem(world.problem), .auth)
        XCTAssertNil(world.change("transcriptionProvider").drain)
        XCTAssertEqual(world.problem, .auth)
    }

    func testReplacedCredentialsAndModelsIgnoreOldFailuresAndSuccesses() {
        for provider in [Provider.gemini, .microsoft, .openAI, .parakeet] {
            for keyChange in [false, true] where !keyChange || !provider.isOnDevice {
                let world = World(provider)
                let old = ServiceRequest(provider: provider, configuration: "a", credentialVersion: UUID())
                world.versions[provider] = keyChange ? UUID() : old.credentialVersion
                world.configuration[provider] = keyChange ? "a" : "b"
                world.problem = .modelAccess
                for answer in [ServiceReply.auth, .words] {
                    XCTAssertFalse(world.monitor.record(answer, for: old, problem: &world.problem))
                    XCTAssertEqual(world.problem, .modelAccess)
                }
                let current = ServiceRequest(provider: provider, configuration: world.configuration[provider] ?? "",
                                             credentialVersion: world.versions[provider])
                XCTAssertTrue(world.monitor.record(.words, for: current, problem: &world.problem))
                XCTAssertNil(world.problem)
                XCTAssertEqual(world.drains, [])
            }
        }
    }

    // MARK: - Apple Speech

    func testLanguageIsAskedAboutBeforeAnythingRetries() async {
        let world = World(.appleSpeech)
        world.monitor.checkLanguage()
        await world.asked(1)
        await world.answer(0, true)
        XCTAssertTrue(world.monitor.isReady)
        XCTAssertEqual(world.drains, [], "learning what was already so fixes nothing")

        world.problem = .modelAccess
        world.language = Locale(identifier: "nl-NL")
        world.configuration[.appleSpeech] = "nl-NL"
        world.change("appleSpeechLocale")
        XCTAssertFalse(world.monitor.isReady)
        XCTAssertEqual(world.drains, [])
        XCTAssertEqual(world.problem, .modelAccess)
        await world.asked(2)
        await world.answer(1, false)
        XCTAssertEqual(world.drains, [])
        XCTAssertEqual(world.problem, .modelAccess)

        world.change("appleSpeechInstalled")
        await world.asked(3)
        await world.answer(2, true)
        XCTAssertTrue(world.monitor.isReady)
        XCTAssertNil(world.problem)
        XCTAssertEqual(world.drains, [.transcriptionConfigChanged])
        // Coming back to the app asks again and finds nothing new.
        world.monitor.checkLanguage()
        await world.asked(4)
        await world.answer(3, true)
        XCTAssertEqual(world.drains.count, 1)
    }

    func testAnswersForAnEarlierLanguageOrServiceAreIgnored() async {
        let world = World(.appleSpeech)
        world.monitor.checkLanguage()
        await world.asked(1)
        world.language = Locale(identifier: "nl-NL")
        world.change("appleSpeechLocale")
        await world.asked(2)
        await world.answer(0, true)
        XCTAssertFalse(world.monitor.isReady, "English is ready, Dutch was chosen")
        XCTAssertEqual(world.drains, [])
        world.provider = .gemini
        world.problem = .auth
        world.change("transcriptionProvider")
        world.problem = .auth
        let before = world.drains
        await world.answer(1, true)
        XCTAssertEqual(world.drains, before)
        XCTAssertEqual(world.problem, .auth)
    }

    func testALateAnswerCannotReplaceTheCurrentOne() async {
        let world = World(.appleSpeech)
        world.monitor.checkLanguage()
        await world.asked(1)
        world.language = Locale(identifier: "nl-NL")
        world.change("appleSpeechLocale")
        await world.asked(2)
        await world.answer(1, true)
        XCTAssertTrue(world.monitor.isReady)
        await world.answer(0, false)
        XCTAssertTrue(world.monitor.isReady)
        XCTAssertEqual(world.drains, [.transcriptionConfigChanged])
    }

    func testALanguageInstalledOutsideTheAppLetsItsRecordingsGo() async {
        let world = World(.appleSpeech)
        world.monitor.checkLanguage()
        await world.asked(1)
        await world.answer(0, false)
        XCTAssertEqual(world.drains, [])
        world.monitor.checkLanguage()
        await world.asked(2)
        await world.answer(1, true)
        XCTAssertEqual(world.drains, [.transcriptionConfigChanged])
    }

    private actor Steps {
        private(set) var taken: [String] = []
        func take(_ step: String) { taken.append(step) }
    }

    func testInstallAnnouncesOnlyAUsableLanguageEvenWithNothingToDownload() async throws {
        for downloads in [false, true] {
            for usable in [false, true] {
                let steps = Steps()
                var announced = 0
                let observer = NotificationCenter.default.addObserver(
                    forName: .gtSettingDidChange, object: "appleSpeechInstalled", queue: nil
                ) { _ in MainActor.assumeIsolated { announced += 1 } }
                defer { NotificationCenter.default.removeObserver(observer) }
                do {
                    try await AppleSpeech.install(
                        Locale(identifier: "nl-NL"), download: { if downloads { await steps.take("download") } },
                        reserve: { await steps.take("reserve") },
                        installed: { await steps.take("check"); return usable }
                    )
                    XCTAssertTrue(usable)
                } catch {
                    XCTAssertTrue(error is AppleSpeech.LanguageUnavailable)
                    XCTAssertFalse(usable)
                }
                let taken = await steps.taken
                XCTAssertEqual(taken, (downloads ? ["download"] : []) + ["reserve", "check"])
                XCTAssertEqual(announced, usable ? 1 : 0)
            }
        }
    }

    // MARK: - With the real settings, scanner and queue

    /// The app's whole path from a settings change to a request.
    func testRestoringAGatewayResumesOnlyTheRecordingMadeForIt() async throws {
        let keys = ["transcriptionProvider", "endpointOverride", "ggufModel"]
        let saved = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, saved) { UserDefaults.standard.set(value, forKey: key) }
            KeychainStore.resetMemory()
        }
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
        // A presence-only probe cannot undo a prior refusal to read this
        // account. Supply the same usable test credential for every run.
        KeychainStore.resetMemory()
        for account in KeychainStore.Account.allCases { KeychainStore.recordPresence(false, account) }
        KeychainStore.remember(key: "fixture")
        let settings = SettingsStore()
        settings.setTranscriptionProvider(.gemini)
        settings.setEndpointOverride("https://first.example")

        func bound(_ status: SessionMeta.Status, code: String?, age: TimeInterval) throws -> URL {
            let folder = try makeRow(status, code: code, age: age)
            var row = meta(folder)
            row.bind(to: try XCTUnwrap(DictationContext.chosenRetrySelection()))
            XCTAssertTrue(store.persist(meta: row, folder: folder))
            return folder
        }
        let waiting = try bound(.queuedForRetry, code: "waiting_model", age: 60)
        let older = try bound(.queuedForRetry, code: "recovered", age: 900)
        let manual = try bound(.failed, code: "manual_retry", age: 800)
        let cancelled = try bound(.cancelled, code: nil, age: 700)

        settings.setEndpointOverride("https://second.example")
        let monitor = ServiceMonitor()
        XCTAssertTrue(monitor.isReady)
        var problem: DictationFailure? = .modelAccess
        await RecoveryScanner(store: store, transcription: stub, currentProvider: SettingsStore.chosenProvider)
            .scanAndRecover()
        let queue = RetryQueue(store: store, transcription: stub, isOnline: { true },
                               currentProvider: SettingsStore.chosenProvider)
        func change(_ key: String, account: KeychainStore.Account? = nil) async {
            guard let drain = monitor.settingChanged(key, account: account?.rawValue, problem: &problem).drain else { return }
            await queue.drain(trigger: drain)
        }
        await queue.drain(trigger: .launch)
        await change("apiKey", account: .openAI)
        await change("parakeetVocabulary")
        XCTAssertEqual(stub.callCount, 0)
        XCTAssertEqual(problem, .modelAccess)
        settings.setEndpointOverride("https://first.example")
        await change("endpointOverride")
        XCTAssertEqual(stub.calls, [waiting.lastPathComponent])
        XCTAssertNil(problem)
        for folder in [older, manual, cancelled] { XCTAssertNil(meta(folder).rawTranscript) }
    }

    func testStoredBatchOnlyModelIsNotReadyThoughItsKeyIsSaved() {
        let keys = ["transcriptionProvider", "modelOverride.openRouter", "ggufModel"]
        let saved = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, saved) { UserDefaults.standard.set(value, forKey: key) }
            KeychainStore.resetMemory()
        }
        UserDefaults.standard.removeObject(forKey: "ggufModel")
        KeychainStore.remember(key: "fixture", .openRouter)
        let settings = SettingsStore()
        settings.setTranscriptionProvider(.openRouter)
        settings.setModelOverride("mistralai/voxtral-mini-transcribe-3-1:batch", for: .openRouter)
        let monitor = ServiceMonitor()
        XCTAssertFalse(monitor.isReady)
        XCTAssertTrue(settings.isProviderReady(.openRouter), "setup must not ask for the key again")
        settings.setModelOverride("openai/gpt-transcribe", for: .openRouter)
        XCTAssertTrue(monitor.isReady)
    }

    // MARK: - Lean correspondence

    func testReplaysTheCheckedReplies() throws {
        let cases = try SelectionCases.load().replies
        XCTAssertEqual(cases.count, 144)
        for row in cases {
            let selected: Provider = row[0] == 0 ? .gemini : .openAI
            let target: Provider = row[1] == 0 ? .gemini : .openAI
            let world = World(selected)
            let problems: [DictationFailure?] = [nil, .auth, .modelAccess]
            let verdict = [ServiceReply.words, .auth, .modelAccess][row[3]]
            let request = ServiceRequest(provider: target, configuration: "chosen", credentialVersion: UUID())
            world.problem = problems[row[2]]
            world.configuration[target] = row[4] == 1 ? "chosen" : "other"
            world.versions[target] = row[5] == 1 ? request.credentialVersion : UUID()
            world.monitor.record(verdict, for: request, problem: &world.problem)
            XCTAssertEqual(world.problem, problems[row[6]], "\(row)")
            XCTAssertEqual(world.drains, [])
            if selected != target {
                world.provider = target
                XCTAssertEqual(world.monitor.visibleProblem(world.problem), problems[row[7]], "\(row)")
                world.change("transcriptionProvider")
                XCTAssertEqual(world.problem, problems[row[7]], "\(row)")
            }
        }
    }

    func testReplaysTheCheckedCorrections() throws {
        for row in try SelectionCases.load().corrections {
            func provider(_ index: Int) -> Provider? { [.gemini, .openAI, nil][index] }
            func snapshot(_ v: [Int]) -> ServiceCorrections.Snapshot {
                .init(provider: provider(v[0]), configuration: "\(v[1])", ready: [false, true, nil][v[2]])
            }
            var corrections = ServiceCorrections(snapshot(row.start))
            var problem: DictationFailure? = [nil, .auth, .modelAccess][row.problem]
            var drains: [Int] = []
            for step in row.steps {
                let change: ServiceCorrections.Change = switch step[0] {
                case 0, 1: .credential(try XCTUnwrap(provider(step[0])))
                case 2, 3: .configuration(try XCTUnwrap(provider(step[0] - 2)))
                default: .other
                }
                let drain = corrections.apply(change, now: snapshot(Array(step[1...3])), problem: &problem)
                drains.append(drain == nil ? 0 : drain == .transcriptionConfigChanged ? 1 : 2)
            }
            XCTAssertEqual(drains, row.drains, "\(row)")
            XCTAssertEqual(problem, [nil, .auth, .modelAccess][row.held], "\(row)")
        }
    }
}

/// Written by `verification/selection/check_lean.py`.
struct SelectionCases: Decodable {
    struct Correction: Decodable { var start: [Int], problem: Int, steps: [[Int]], drains: [Int], held: Int }
    struct Save: Decodable { var shapes: [Int], events: [String], pair: [Int], commits: Int, outcomes: [String] }
    var corrections: [Correction], saves: [Save], replies: [[Int]]

    static func load() throws -> SelectionCases {
        guard let path = ProcessInfo.processInfo.environment["JOT_SELECTION_CASES"] else {
            throw XCTSkip("Run verification/selection/check_lean.py and set JOT_SELECTION_CASES")
        }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }
}
