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

/// Whose turn it is on one on-device runtime: one native call at a time, and a
/// dictation always before a saved recording.
///
/// The runtimes are actors that decode without suspending, so a ten-minute
/// recording from History used to hold a new dictation until it ran out of
/// time. A dictation now stops that run, goes next, and the recording starts
/// again from its audio once nobody is waiting.
///
/// A turn ends when the native call returns, not when its request does.
/// `TimeoutPolicy.withDeadline` gives up on a call that ignores cancellation,
/// and neither a model load nor a GGUF encoder pass can be interrupted
/// (transcribe.h, "Cancellation", at af4ea6d and upstream, 2026-12-31).
actor LocalTurn {
    /// Waiting for somebody else's run is not a failed decode.
    struct AdmissionExpired: Error {}

    // ContinuousClock advances through sleep. Task.sleep(until:) wakes on
    // cancellation too. Apple Swift concurrency reference, 2026-12-31.
    struct AdmissionClock: Sendable {
        var now: @Sendable () -> ContinuousClock.Instant = { .now }
        var sleepUntil: @Sendable (ContinuousClock.Instant) async -> Void = {
            try? await Task.sleep(until: $0, clock: .continuous)
        }
    }

    private let admission: AdmissionClock

    init(admission: AdmissionClock = .init()) { self.admission = admission }

    private final class Run {
        let id = UUID()
        let givesWay: Bool
        /// A dictation asked for the model during this run.
        private(set) var wasStopped = false
        var stopNative: (@Sendable () -> Void)?
        var granted: CheckedContinuation<Void, any Error>?

        init(givesWay: Bool) { self.givesWay = givesWay }

        func stop() {
            wasStopped = true
            stopNative?()
        }
    }

    private var current: Run?
    /// In order of arrival. Empty whenever `current` is nil.
    private var waiting: [Run] = []
    var waitingCount: Int { waiting.count }

    /// Runs `native` when this request's turn comes.
    ///
    /// A dictation's deadline covers its wait, so a call that will not return
    /// fails it on time and it never enters the runtime. A saved recording's
    /// runs each get their own deadline, plus one shared budget for waiting.
    func transcript(
        of cafURL: URL, context: DictationContext?,
        errorPrefix: String, artifactLabel: String, deadline: TimeInterval,
        native: @escaping @Sendable (_ until: ContinuousClock.Instant) async throws -> EngineTranscript
    ) async throws -> EngineTranscript {
        guard let context, context.isSaved else {
            let until = ContinuousClock.now + .seconds(deadline)
            return try await LocalEngine.run(errorPrefix: errorPrefix, artifactLabel: artifactLabel, deadline: deadline) {
                try await self.dictation { try await native(until) }
            }
        }
        var remaining = Duration.seconds(deadline)
        while true {
            try Task.checkCancellation()
            guard remaining > .zero else { throw AdmissionExpired() }
            let start = admission.now()
            let run = try await enter(givesWay: true, until: start + remaining)
            do {
                // A late grant may beat its timer to the actor. Return that
                // unused turn immediately, before starting native work.
                remaining -= admission.now() - start
                guard remaining > .zero else { throw AdmissionExpired() }
                try Self.checkStillWanted(cafURL, context)
            } catch {
                leave(run)
                throw error
            }
            let id = run.id
            let until = ContinuousClock.now + .seconds(deadline)
            let result: Result<EngineTranscript, any Error>
            do {
                result = .success(try await LocalEngine.run(
                    errorPrefix: errorPrefix, artifactLabel: artifactLabel, deadline: deadline
                ) {
                    try await self.hold(id) { try await native(until) }
                })
            } catch {
                result = .failure(error)
            }
            // An answer that was already whole is kept. Anything else from a
            // stopped run says nothing about the recording, so it is not a
            // failure the queue may count.
            if case .success(let heard) = result, !heard.isPartial { return heard }
            guard run.wasStopped else { return try result.get() }
            try Task.checkCancellation()
            Log.transcription.info("\(artifactLabel, privacy: .public) gave way to a dictation")
        }
    }

    /// Loads a model ahead of a dictation, unless the runtime is busy: queued
    /// behind a run, the load would only make the dictation wait longer.
    func warmUp(_ load: @escaping @Sendable () async -> Void) async {
        guard current == nil else { return }
        let run = Run(givesWay: false)
        current = run
        try? await hold(run.id, load)
    }

    private func dictation(_ native: @escaping @Sendable () async throws -> EngineTranscript) async throws -> EngineTranscript {
        try await hold(try await enter(givesWay: false).id, native)
    }

    /// Asking for a turn and stopping the saved run are one step, as are
    /// finding nobody waiting and taking the turn. Nothing can slip between.
    private func enter(givesWay: Bool, until end: ContinuousClock.Instant? = nil) async throws -> Run {
        try Task.checkCancellation()
        let run = Run(givesWay: givesWay)
        guard let current else {
            self.current = run
            return run
        }
        if !givesWay, current.givesWay { current.stop() }
        let id = run.id
        waiting.append(run)
        let timer = end.map { deadline in
            Task {
                await admission.sleepUntil(deadline)
                if !Task.isCancelled { withdraw(id, throwing: AdmissionExpired()) }
            }
        }
        defer { timer?.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { park(id, until: $0) }
        } onCancel: {
            Task { await self.withdraw(id) }
        }
        return run
    }

    /// Runs before anything else can use the actor, so `id` is still waiting.
    private func park(_ id: UUID, until granted: CheckedContinuation<Void, any Error>) {
        waiting.first { $0.id == id }?.granted = granted
        // A cancel from here on finds the continuation in place.
        if Task.isCancelled { withdraw(id) }
    }

    private func withdraw(_ id: UUID, throwing error: any Error = CancellationError()) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).granted?.resume(throwing: error)
    }

    /// Runs `native` in the turn `id` already has and ends that turn once it
    /// returns, even if its request was over long before.
    private func hold<T: Sendable>(_ id: UUID, _ native: @escaping @Sendable () async throws -> T) async throws -> T {
        guard let run = current, run.id == id else { throw CancellationError() }
        defer { leave(run) }
        try Task.checkCancellation()
        guard !run.wasStopped else { throw CancellationError() }
        let call = Task { try await native() }
        run.stopNative = { call.cancel() }
        return try await withTaskCancellationHandler { try await call.value } onCancel: { call.cancel() }
    }

    private func leave(_ run: Run) {
        guard current === run else { return }
        current = nil
        guard let next = waiting.firstIndex(where: { !$0.givesWay }) ?? waiting.indices.first else { return }
        let run = waiting.remove(at: next)
        current = run
        run.granted?.resume()
    }

    /// A saved recording may have waited a long time for this turn.
    private static func checkStillWanted(_ cafURL: URL, _ context: DictationContext) throws {
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: cafURL.path) else { throw CocoaError(.fileReadNoSuchFile) }
        // The queue reads `.offline` as "leave every row as it is", which is
        // what a switch of service asks of rows made for this one. Retry names
        // its service, so a switch does not apply to it.
        guard context.wasAskedForAgain || SettingsStore().selectedProvider == context.provider else {
            throw TranscriptionError.offline
        }
    }
}
