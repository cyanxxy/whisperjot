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

import Foundation
import Network

/// What a transcription failure means for a row that is waiting to be retried.
/// The drain, the manual Retry and crash recovery all classify through this,
/// so the three can never disagree about whether a row keeps its promise.
enum RetryDisposition: Equatable {
    /// Genuinely offline: stop the whole drain and touch nothing — every
    /// remaining row would fail the same way, and none of it is their fault.
    case offline
    /// Per-minute throttle: account-wide and self-clearing. Stop quietly.
    case throttled
    /// Account-wide wall (bad key, daily quota): stop, keep every row's
    /// promise, tell the user once. `code` is what a failed row carries.
    case accountWall(TranscriptionError, code: String)
    /// Configuration-wide wall (model/endpoint): this row fails "model" and the
    /// drain stops — the rest would hit the same wall until the user changes
    /// Settings → Advanced, which re-drains them.
    case configWall(message: String)
    /// Might work next time (5xx, timeout, unparseable 200 from a captive
    /// portal): count an attempt against THIS row and move on to the next one.
    case transient(code: String)
    /// Will never work as-is: fail the row; it stays manually retryable.
    case permanent(code: String, message: String?)

    /// `online` is the path monitor's view: a transport error while the path
    /// is unsatisfied is offline, not a row-specific failure.
    static func classify(_ error: Error, online: Bool) -> RetryDisposition {
        guard let error = error as? TranscriptionError else {
            if error is FLACEncoder.EncodeError || error is WAVEncoder.EncodeError {
                // Corrupt or empty CAF (a crash at key-down): no re-send will
                // ever read it, so the row must not sit "Waiting for network".
                return .permanent(code: "audio_unreadable", message: String(describing: error))
            }
            return .permanent(code: "retry_unexpected", message: String(describing: error))
        }
        switch error {
        case .offline:
            return .offline
        case .network, .timeout:
            return online ? .transient(code: error.errorCode) : .offline
        case .localModel:
            // The row's own failure whatever the path is doing: it spends an
            // attempt and the drain carries on.
            return .transient(code: error.errorCode)
        case .openRouterLimit(_, let reset):
            return reset == nil ? .accountWall(error, code: error.errorCode) : .throttled
        case .rateLimitedTransient, .retryAfter:
            return .throttled
        case .auth, .rateLimitedDaily, .accountAction:
            return .accountWall(error, code: error.errorCode)
        case .modelUnavailable:
            return .configWall(message: error.errorDetail ?? "")
        case .retryManually, .badRequest, .emptyTranscript, .untranscribedSpeech, .safetyBlocked, .noSpeech:
            return .permanent(code: error.errorCode, message: error.errorDetail)
        }
    }
}

/// The offline queue (F1, critic reconciliation #5): drains on network-restored,
/// on launch, and when the user changes something that can lift a wall (API
/// key, model/endpoint); one session at a time; drained results NOTIFY and land
/// in History — never auto-insert (focus is long gone). Simple policy: no
/// exponential ladders; those signals ARE the retry schedule.
///
/// One row that always fails must never hold the rest hostage: only a genuine
/// offline condition (or an account/config wall that every row would hit)
/// stops a drain. Anything else counts an attempt against that row and moves
/// on; after `maxAttempts` or 24 h of trying, the row fails with
/// "retry_exhausted" and stays manually retryable (failure-matrix timeout policy).
@MainActor
public final class RetryQueue {
    /// Why a drain is running — decides which failed rows are worth re-sending.
    public enum DrainTrigger: Hashable, Sendable, CaseIterable {
        case launch
        case networkRestored
        /// A key was saved: "auth" walls may have lifted, and a new key has its
        /// own quota and model access.
        case apiKeyChanged
        /// Model, endpoint or transport changed in Settings → Advanced.
        case transcriptionConfigChanged

        var failedCodes: Set<String> {
            var codes = Set(HistoryStore.transientErrorCodes)
            switch self {
            case .launch: codes.formUnion(["auth", "quota"])
            case .networkRestored: break
            case .apiKeyChanged: codes.formUnion(["auth", "quota", "model"])
            case .transcriptionConfigChanged: codes.insert("model")
            }
            return codes
        }

        // The shared trigger vector describes the common failure codes.
        // These scheduled and account failures are new to the Mac client.
        var eligibleFailedCodes: Set<String> {
            var codes = failedCodes.union(["quota", "retry_after"])
            if self == .apiKeyChanged { codes.insert("account_action") }
            return codes
        }

        /// Whether a "quota" row may be re-sent even on the same quota day.
        var mayLiftQuota: Bool { self == .launch || self == .apiKeyChanged }

        /// The trigger to drain next out of `pending`: the first one declared
        /// (`CaseIterable` synthesizes `allCases` in declaration order).
        /// Taking an arbitrary element instead (`Set.popFirst()`) drained queued
        /// signals in a different order from launch to launch — Swift reseeds
        /// its hash per process — and in a different order from Windows, which
        /// pops the lowest bit of its pending mask. Order decides which trigger
        /// claims a row both of them fetch, and every drain fetches "quota".
        /// Pinned by `shared/vectors/drain-triggers.json`.
        static func next(from pending: Set<DrainTrigger>) -> DrainTrigger? {
            allCases.first { pending.contains($0) }
        }
    }

    /// The retry budget: how many drains may try a row, and how long it stays
    /// worth trying. `nonisolated` because a constant is not main-actor state —
    /// and because `shared/vectors/recovery.json` pins these so the two
    /// platforms cannot drift apart on how long a queued dictation is kept.
    nonisolated static let maxAttempts = 5
    nonisolated static let retryWindow: TimeInterval = 24 * 3600

    private let store: HistoryStore
    private let transcription: TranscriptionServicing
    private let monitor = NWPathMonitor()
    private let isOnlineOverride: (@MainActor () -> Bool)?
    private let now: () -> Date
    private let audioRetentionDays: () -> Int
    private let currentProvider: () -> SettingsStore.TranscriptionProvider?
    private var draining = false
    private(set) var connectionGeneration = 0
    private var lateArrivals: Set<String> = []
    private var heldForWake: Set<String> = []
    private enum Admission { case active, asleep, closed }
    private var admission = Admission.active
    // Exactly one drain owns the candidate list. Keep its position across
    // sleep so waking cannot spend a second attempt on an earlier failure.
    private var pausedDrain: CheckedContinuation<Void, Never>?

    func pauseForSleep() {
        if admission != .closed { admission = .asleep }
    }

    func closeAdmission() {
        admission = .closed
        pausedDrain?.resume()
        pausedDrain = nil
    }

    func holdForWake(_ id: UUID) {
        heldForWake.insert(id.uuidString)
    }

    func releaseSleepRecordings() {
        guard admission != .closed else { return }
        admission = .active
        pausedDrain?.resume()
        pausedDrain = nil
        guard !heldForWake.isEmpty || hasPendingWork else { return }
        // A wake is not a network transition. Retry just the interrupted
        // sessions, coalescing with a drain that may already be running.
        lateArrivals.formUnion(heldForWake)
        heldForWake.removeAll()
        Task { await runPending() }
    }
    private var lastPathStatus = NWPath.Status.unsatisfied
    /// The monitor has reported at least once. Before that, `currentPath` is a
    /// placeholder that reads unsatisfied whatever the network is doing.
    private var pathKnown = false
    /// `start()` has run: network-restored drains may go.
    private var started = false
    /// Triggers waiting to drain. Dropping the ones that arrive while a drain
    /// runs lost real signals: a key fixed during a long drain never re-opened
    /// its "auth" rows.
    private typealias Provider = SettingsStore.TranscriptionProvider
    private var pendingTriggers: Set<DrainTrigger> = []
    private var pendingRepairs: [Provider: Set<DrainTrigger>] = [:]
    // Admission can time out while the repair that would reopen a "model"
    // row is waiting. Carry that eligibility to the next full pass only.
    private var deferredModelRepairs: Set<Provider> = []

    private var hasPendingWork: Bool {
        !pendingTriggers.isEmpty || !pendingRepairs.isEmpty || !lateArrivals.isEmpty
    }

    public var onDrained: ((Int) -> Void)?
    /// Fired once per blocked drain: the queue hit an account-level wall
    /// (auth/daily quota) or a configuration wall (model/endpoint) — rows KEEP
    /// their promise and retry on the next signal that can lift it (launch,
    /// key change, model/endpoint change, a new quota day).
    public var onDrainBlocked: ((ServiceRequest, TranscriptionError) -> Void)?
    /// The live session's folder (`DictationCoordinator.activeSessionFolder`).
    /// That row is the coordinator's until it lets go of it — see `retrySingle`.
    public var activeSessionFolder: @MainActor () -> URL? = { nil }
    /// One-time attempts can prove that a service failed without
    /// authorizing another upload or a queued-recordings notice.
    public var onServiceReply: ((ServiceRequest, ServiceReply) -> Void)?
    /// A trigger can already be waiting when recovery or another row
    /// discovers a broken service. An explicit Retry still goes through.
    public var mayRetryAutomatically: (SettingsStore.TranscriptionProvider) -> Bool = { _ in true }

    public init(
        store: HistoryStore,
        transcription: TranscriptionServicing,
        isOnline: (@MainActor () -> Bool)? = nil,
        now: @escaping () -> Date = Date.init,
        audioRetentionDays: @escaping () -> Int = { SettingsStore().audioRetentionDays },
        currentProvider: @escaping () -> SettingsStore.TranscriptionProvider? = { SettingsStore().selectedProvider }
    ) {
        self.store = store
        self.transcription = transcription
        self.isOnlineOverride = isOnline
        self.now = now
        self.audioRetentionDays = audioRetentionDays
        self.currentProvider = currentProvider
        // Watching from creation, not from start(): the app calls start() only
        // once crash recovery has finished, and a manual Retry or a key-change
        // drain in that window read a monitor that had never been started —
        // every transport error looked offline.
        if isOnlineOverride == nil { startMonitoring() }
    }

    deinit {
        monitor.cancel()
    }

    var isOnline: Bool {
        if let isOnlineOverride { return isOnlineOverride() }
        // Unknown is not offline. Guessing offline turns a row's real failure
        // into "waiting for network"; guessing online costs one attempt.
        return Self.isUsable(pathKnown ? monitor.currentPath.status : nil)
    }

    // Apple NWPath.Status (2026-12-25): a new connection can activate
    // .requiresConnection. Only .unsatisfied confirms an outage.
    static func isUsable(_ status: NWPath.Status?) -> Bool {
        status != .unsatisfied
    }

    /// A way out appeared: a satisfied path, or any usable one after none.
    static func isRestored(from was: NWPath.Status, to now: NWPath.Status) -> Bool {
        now != was && isUsable(now) && (was == .unsatisfied || now == .satisfied)
    }

    private func startMonitoring() {
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let cameOnline = Self.isRestored(from: self.lastPathStatus, to: path.status)
                self.lastPathStatus = path.status
                self.pathKnown = true
                // Before start(), the launch drain is still to come and covers
                // everything a network-restored drain would send.
                if cameOnline, self.started {
                    Log.history.info("RetryQueue: network restored — draining")
                    await self.drain(trigger: .networkRestored)
                }
            }
        }
        monitor.start(queue: .main)
    }

    public func start(excluding deferredProvider: SettingsStore.TranscriptionProvider? = nil) async {
        started = true
        // Recovery already waited a full admission budget on this runtime.
        // A switch during recovery still deserves its own launch drain.
        if let deferredProvider, currentProvider() == deferredProvider { return }
        await drain(trigger: .launch)
    }

    public func drain(trigger: DrainTrigger = .networkRestored) async {
        guard admission != .closed else { return }
        // Launch covers path changes suppressed while recovery was running.
        switch trigger {
        case .networkRestored, .launch:
            connectionGeneration += 1
            pendingTriggers.insert(trigger)
        case .apiKeyChanged, .transcriptionConfigChanged:
            // A switch during a long request must not give the new
            // provider a repair (or a new quota day) intended for the old.
            guard let provider = currentProvider() else { return }
            pendingRepairs[provider, default: []].insert(trigger)
        }
        await runPending()
    }

    /// The reconnect may already have queried History before this row landed.
    /// Catch up just this row, without retrying unrelated failures.
    func didPark(_ id: UUID, since generation: Int) {
        guard generation != connectionGeneration, isOnline else { return }
        lateArrivals.insert(id.uuidString)
        Task { await runPending() }
    }

    private func runPending() async {
        guard !draining, admission == .active else { return }
        draining = true
        // Only a new path can retry a connection failure in the same cycle.
        // Walled rows stay eligible for a trigger that can lift their wall.
        var attempted: [String: Attempt] = [:]
        var previous: SettingsStore.TranscriptionProvider?
        while admission == .active && hasPendingWork {
            let selected = currentProvider()
            let trigger = takeNextPendingTrigger(for: selected)
            // Any remaining repairs belong to other providers.
            guard trigger != nil || !lateArrivals.isEmpty else { break }
            let only = trigger == nil ? lateArrivals : nil
            lateArrivals.removeAll()
            guard let provider = selected else { continue }
            if previous != provider { attempted.removeAll() }
            previous = provider
            await runDrain(trigger ?? .networkRestored, only: only, provider: provider, attempted: &attempted)
        }
        draining = false
    }

    private func takeNextPendingTrigger(for provider: Provider?) -> DrainTrigger? {
        let repairs = provider.flatMap { pendingRepairs[$0] } ?? []
        guard let next = DrainTrigger.next(from: pendingTriggers.union(repairs)) else { return nil }
        pendingTriggers.remove(next)
        if let provider, repairs.contains(next) {
            pendingRepairs[provider]?.remove(next)
            if pendingRepairs[provider]?.isEmpty == true { pendingRepairs[provider] = nil }
        }
        return next
    }

    private enum Attempt { case connection(Int), other }

    private func runDrain(_ trigger: DrainTrigger, only: Set<String>?,
                          provider: SettingsStore.TranscriptionProvider, attempted: inout [String: Attempt]) async {
        // "quota" rows are always fetched; process() decides whether this
        // trigger or a new quota day lets them go.
        var codes = trigger.eligibleFailedCodes
        if only == nil, deferredModelRepairs.remove(provider) != nil { codes.insert("model") }
        let retryable = store.retryableRecords(failedCodes: codes.sorted())
            .filter { only?.contains($0.id) ?? true }
        guard !retryable.isEmpty else { return }
        var recoveredCount = 0
        defer { if recoveredCount > 0 { onDrained?(recoveredCount) } }

        for record in retryable {
            while admission == .asleep {
                await withCheckedContinuation { pausedDrain = $0 }
            }
            guard admission == .active, currentProvider() == provider else { return }
            guard !heldForWake.contains(record.id) else { continue }
            if let prior = attempted[record.id] {
                guard trigger == .launch || trigger == .networkRestored,
                      case .connection(let generation) = prior, generation != connectionGeneration else { continue }
            }
            switch await processQueued(record, trigger: trigger, eligibleCodes: codes, provider: provider) {
            case .recovered:
                recoveredCount += 1
            case .failed, .skipped:
                continue
            case .transient(let cause):
                attempted[record.id] = cause
                continue
            case .localBusy:
                coalesceBlockedPass(for: provider, handlingRepair: codes.contains("model"))
                return
            case .offline:
                Log.history.info("RetryQueue: offline — pausing drain")
                return
            case .throttled:
                Log.history.info("RetryQueue: rate limited — pausing drain until the next signal")
                return
            case .blocked(let request, let error):
                // Walls apply to every remaining row: stop, keep their status,
                // tell the user ONCE — never silently convert "will retry
                // automatically" into permanent failures.
                Log.history.warning("RetryQueue: drain blocked (\(String(describing: error))) — keeping queue intact")
                onDrainBlocked?(request, error)
                return
            }
        }
    }

    /// Do not wait another full budget on each pending signal from this
    /// pass. A newly selected service can still make progress immediately.
    private func coalesceBlockedPass(for provider: Provider, handlingRepair: Bool = false) {
        if pendingRepairs.removeValue(forKey: provider) != nil || handlingRepair {
            deferredModelRepairs.insert(provider)
        }
        guard currentProvider() == provider else { return }
        pendingTriggers.removeAll()
        lateArrivals.removeAll()
    }

    // MARK: - Manual Retry

    /// User-facing outcome of a manual Retry — every case is shown; a silent
    /// no-op reads as broken.
    public enum RetryOutcome: Equatable, Sendable {
        /// Re-transcribed; the new text is in History.
        case recovered
        /// Re-transcribed, but the model stopped before the end of the audio.
        case recoveredPartly
        /// Offline: the row now waits for the network and drains automatically.
        case queuedForNetwork
        /// A one-time request to another destination went offline. The original still owns the row.
        case waitingForOriginalService
        /// A failed one-time request leaves this recording manual-only.
        case manualRetryRequired
        /// Metadata cannot be read safely. The recording may still be present.
        case detailsUnavailable
        /// Offline, and the row already has its words — nothing changed.
        case offline
        /// Account/config wall — `onDrainBlocked` has told the user which.
        case blocked
        /// Re-transcription failed; the row carries the details.
        case failed
        /// Re-transcription failed; the row's existing text is untouched.
        case failedKeptText
        /// The row still exists but its metadata could not be replaced.
        case saveFailed
        /// The user saved a fix while the retry ran; the fix stands.
        case keptCorrection
        /// No audio left to transcribe (retention, or never captured).
        case audioGone(hasText: Bool)
        /// The row was deleted while the retry ran.
        case deleted
        case busy
        /// No local decode could begin within the waiting budget.
        case localBusy
        /// The row is still being dictated or transcribed — nothing was sent.
        case inFlight
    }

    /// Manual Retry from History: ALWAYS re-transcribes from the audio, for any
    /// row — including ones that already have text (the user is asking for a
    /// second opinion, not for the stored transcript back). Shares the
    /// draining guard so it can't double-process a record the drain is
    /// already sending (audit L20).
    public func retrySingle(_ record: DictationRecord, provider: SettingsStore.TranscriptionProvider? = nil) async -> RetryOutcome {
        guard let provider = provider ?? currentProvider() else { return .failed }
        var selection = DictationContext()
        selection.select(provider)
        return await retrySingle(record, selection: selection)
    }

    public func retrySingle(_ record: DictationRecord, selection: DictationContext) async -> RetryOutcome {
        guard !draining, admission == .active else { return .busy }
        guard selection.provider != nil else { return .failed }
        // History shows a row as soon as it has a transcript — while the
        // coordinator is still inserting it. A re-upload then would race the
        // coordinator's own final meta write, and whichever landed last won.
        guard !isInFlight(record) else { return .inFlight }
        draining = true
        let outcome = await processManual(record, selection: selection)
        draining = false
        // Signals that arrived meanwhile still run — but the user's notice for
        // THIS row must not wait behind a whole drain.
        if hasPendingWork {
            Task { await self.runPending() }
        }
        return outcome
    }

    // MARK: - Processing

    private enum ProcessResult { case recovered, failed, skipped, transient(Attempt), offline, throttled, localBusy, blocked(ServiceRequest, TranscriptionError) }

    /// The automatic drain's handling of one row.
    private func processQueued(_ record: DictationRecord, trigger: DrainTrigger,
                               eligibleCodes: Set<String>, provider: Provider) async -> ProcessResult {
        let folder = record.folderURL
        // The index can still describe a previous occupant of a salvaged folder.
        guard var meta = store.currentMeta(for: record), !meta.requiresManualRetry,
              (meta.retryAttempts ?? 0) < Self.maxAttempts,
              (meta.status == .queuedForRetry && meta.errorCode != "recovered") ||
              (meta.status == .failed && eligibleCodes.contains(meta.errorCode ?? ""))
        else { return .skipped }
        // A spent daily quota stays spent until the quota day turns over —
        // re-sending on every network flap just re-hits the wall.
        // A restart alone cannot change a known Gemini quota. Older rows
        // without a captured destination retain the shared launch policy.
        let mayLiftQuota = trigger == .apiKeyChanged || (trigger.mayLiftQuota && meta.endpointID == nil)
        if meta.status == .failed, meta.errorCode == "quota", !mayLiftQuota,
           !Self.isNewQuotaDay(since: meta.lastRetryAt ?? meta.startedAt, now: now()) {
            return .skipped
        }
        // Transcript already exists (crash after transcription, audio since
        // purged): recover the WORDS instead of dead-ending on missing audio.
        if meta.containsWords {
            meta.status = .recovered
            if !meta.isPartial { meta.errorCode = nil }
            return finish(meta, folder: folder) ? .recovered : .skipped
        }
        let cafURL = FileLayout.audioCAF(in: folder)
        switch FileLayout.audioAvailability(in: folder) {
        case .available: break
        case .unreadable: return .skipped
        case .missing:
            meta.status = .failed
            meta.errorCode = "audio_purged"
            store.persist(meta: meta, folder: folder)
            return .failed
        }
        // Waits, promise intact, for the service it was made for; Retry in
        // History sends it to the one chosen now.
        var context = meta.dictationContext
        context.select(provider)
        guard meta.mayGo(to: context), let request = context.serviceRequest,
              mayRetryAutomatically(provider) else { return .skipped }
        if provider == .tinyASR, !SettingsStore().isProviderReady(provider) { return .skipped }
        let original = meta
        if let earliest = meta.retryNotBefore {
            guard trigger == .apiKeyChanged || now() >= earliest else { return .skipped }
            meta.retryNotBefore = nil
        }
        if let first = meta.firstRetryAt, now().timeIntervalSince(first) >= Self.retryWindow {
            fail(&meta, folder: folder, code: "retry_exhausted",
                 message: "Stopped retrying automatically after 24 hours. Retry to try again.")
            return .failed
        }
        let generation = connectionGeneration
        do {
            try await transcribe(&meta, cafURL: cafURL, context: context)
            guard store.currentMeta(for: record) == original else { return .skipped }
            return finish(meta, folder: folder) ? .recovered : .skipped
        } catch is LocalTurn.AdmissionExpired {
            return .localBusy
        } catch {
            guard store.currentMeta(for: record) == original else { return .skipped }
            // A resource or key change during encoding revokes this
            // dispatch, not the original row's eligibility for a later one.
            if !context.authorizationIsCurrent,
               error as? TranscriptionError == .retryManually { return .skipped }
            switch RetryDisposition.classify(error, online: isOnline) {
            case .offline:
                return .offline
            case .throttled:
                if let date = (error as? TranscriptionError)?.retryDate {
                    meta.retryNotBefore = date
                    // A long budget hold must not consume the 24-hour
                    // transport retry window. Keep the attempt count.
                    if let first = meta.firstRetryAt {
                        meta.firstRetryAt = first.addingTimeInterval(max(0, date.timeIntervalSince(now())))
                    }
                    fail(&meta, folder: folder, code: "retry_after", message: (error as? TranscriptionError)?.errorDetail)
                }
                return .throttled
            case .accountWall(let wall, _):
                recordAccountFailure(wall, meta: &meta, folder: folder)
                return .blocked(request, wall)
            case .configWall(let message):
                fail(&meta, folder: folder, code: "model", message: message)
                return .blocked(request, error as? TranscriptionError ?? .modelUnavailable(model: "", detail: message))
            case .permanent(code: "empty", message: _):
                // One silent answer is an attempt, not a verdict, and the row
                // keeps the code that says what it waits for. A row from before
                // `provider` was recorded may be answered by another service
                // than it was made for, which may not know its language.
                return spendAttempt(&meta, folder: folder, code: "empty", keepingCode: true)
            case .permanent(let code, let message):
                fail(&meta, folder: folder, code: code, message: message)
                Log.history.warning("RetryQueue: permanent failure (\(code, privacy: .public)) for \(meta.id, privacy: .public)")
                return .failed
            case .transient(let code):
                // EngineHTTP reports URL errors as numbers. HTTP responses and
                // malformed replies share the network code but a new path cannot fix them.
                let cause: Attempt = switch error as? TranscriptionError {
                case .timeout: .connection(generation)
                case .network(let detail) where Int(detail) != nil: .connection(generation)
                default: .other
                }
                return spendAttempt(&meta, folder: folder, code: code, cause: cause)
            }
        }
    }

    /// Counts one drain's failure against the row's budget. Queued rows stay
    /// queued; failed rows carry a code that a later drain picks up again.
    private func spendAttempt(
        _ meta: inout SessionMeta, folder: URL, code: String, keepingCode: Bool = false, cause: Attempt = .other
    ) -> ProcessResult {
        let at = now()
        let attempts = (meta.retryAttempts ?? 0) + 1
        let first = meta.firstRetryAt ?? at
        meta.retryAttempts = attempts
        meta.firstRetryAt = first
        meta.lastRetryAt = at
        if attempts >= Self.maxAttempts || at.timeIntervalSince(first) >= Self.retryWindow {
            let id = meta.id
            Log.history.warning("RetryQueue: giving up on \(id, privacy: .public) after \(attempts) attempt(s) (\(code, privacy: .public))")
            fail(&meta, folder: folder, code: "retry_exhausted",
                 message: "Stopped retrying automatically after \(attempts) attempts (last error: \(code)). Retry to try again.")
            return .failed
        }
        if meta.status == .failed, !keepingCode { meta.errorCode = code }
        store.persist(meta: meta, folder: folder)
        return .transient(cause)
    }

    /// The user's manual Retry of one row: force a re-transcription from audio.
    private func processManual(_ record: DictationRecord, selection: DictationContext) async -> RetryOutcome {
        guard let request = selection.serviceRequest, request.provider == selection.provider else { return .failed }
        let folder = record.folderURL
        guard var meta = store.currentMeta(for: record) else { return readFailure(record) }
        let original = meta
        let hadText = meta.containsWords
        let cafURL = FileLayout.audioCAF(in: folder)
        let audio = FileLayout.audioAvailability(in: folder)
        guard audio == .available else {
            if audio == .missing, !hadText, !meta.requiresManualRetry {
                meta.status = .failed
                meta.errorCode = "audio_purged"
                store.persist(meta: meta, folder: folder)
            }
            return .audioGone(hasText: hadText)
        }
        // Asking again starts a new budget, or a day-old row would be given up
        // on at the very reconnect the notice promised to send it on.
        meta.retryAttempts = nil
        meta.firstRetryAt = nil
        var attempt = meta
        var context = selection
        context.targetAppBundleID = meta.targetAppBundleID
        context.targetAppName = meta.targetAppName
        context.wasAskedForAgain = true
        attempt.bind(to: context)
        do {
            try await transcribe(&attempt, cafURL: cafURL, context: context)
            guard let current = store.currentMeta(for: record) else { return readFailure(record) }
            // `attempt` was built from meta read before the upload. Writing it
            // now would put back the text the user just corrected, and nothing
            // would say so.
            if current.correctionID != original.correctionID || current.cleanedTranscript != original.cleanedTranscript {
                Log.history.info("RetryQueue: \(meta.id, privacy: .public) was corrected during its retry — keeping the correction")
                return .keptCorrection
            }
            guard current == original else { return .detailsUnavailable }
            // A second opinion that stopped early replaces only a transcript
            // that had as well, and heard less.
            if attempt.isPartial, let had = meta.rawTranscript ?? meta.cleanedTranscript,
               !(meta.isPartial && (attempt.rawTranscript ?? "").utf16.count > had.utf16.count) {
                Log.history.info("RetryQueue: the retry of \(meta.id, privacy: .public) stopped early — original text kept")
                return .failedKeptText
            }
            guard finish(attempt, folder: folder) else { return writeFailure(in: folder) }
            return attempt.isPartial ? .recoveredPartly : .recovered
        } catch {
            if error is LocalTurn.AdmissionExpired { coalesceBlockedPass(for: request.provider) }
            guard let current = store.currentMeta(for: record) else { return readFailure(record) }
            guard current == original else { return .detailsUnavailable }
            if error is LocalTurn.AdmissionExpired { return .localBusy }
            let disposition = RetryDisposition.classify(error, online: isOnline)
            // A one-time attempt cannot confer automatic authorization, even
            // when a missing provider would match every possible destination.
            guard !meta.requiresManualRetry else { return .manualRetryRequired }
            if hadText {
                // Never-lose-words: a failed SECOND opinion must not cost the
                // first one. The row, its text and its status stay exactly as
                // they were.
                Log.history.info("RetryQueue: manual re-transcription failed (\(String(describing: error))) — original text kept")
                switch disposition {
                case .offline: return .offline
                case .accountWall(let wall, _):
                    onDrainBlocked?(request, wall)
                    return .blocked
                default: return .failedKeptText
                }
            }
            // A one-time send elsewhere must never turn a manual-only
            // recording into a queued upload or spend the owner's budget.
            guard meta.mayGo(to: context) else {
                if case .accountWall(let wall, _) = disposition {
                    onDrainBlocked?(request, wall)
                    return .blocked
                }
                return disposition == .offline ? .waitingForOriginalService : .failed
            }
            meta.retryNotBefore = (error as? TranscriptionError)?.retryDate
            switch disposition {
            case .offline:
                // Make the promise true: the row now drains on reconnect.
                meta.status = .queuedForRetry
                meta.errorCode = "offline"
                guard store.persist(meta: meta, folder: folder) else { return writeFailure(in: folder) }
                return .queuedForNetwork
            case .accountWall(let wall, _):
                recordAccountFailure(wall, meta: &meta, folder: folder)
                onDrainBlocked?(request, wall)
                return .blocked
            default:
                let (code, message): (String, String?) = switch disposition {
                case .throttled: (meta.retryNotBefore == nil ? "rate_limit" : "retry_after", (error as? TranscriptionError)?.errorDetail)
                case .configWall(let msg): ("model", msg)
                case .permanent(let code, let msg): (code, msg)
                case .transient(let code): (code, nil)
                default: ("unknown", nil)
                }
                fail(&meta, folder: folder, code: code, message: message)
                return .failed
            }
        }
    }

    // MARK: - Helpers

    private func recordAccountFailure(_ wall: TranscriptionError, meta: inout SessionMeta, folder: URL) {
        meta.lastRetryAt = now()
        if wall == .auth, meta.status == .queuedForRetry, meta.errorCode != "recovered" {
            store.persist(meta: meta, folder: folder)
            return
        }
        // Gemini rate limits, 2026-12-30. An offline row that gets a
        // daily refusal must now wait for Pacific midnight too.
        if wall != .auth { meta.firstRetryAt = nil }
        fail(&meta, folder: folder, code: wall.errorCode, message: wall.errorDetail)
    }

    /// Statuses only a running session holds. RecoveryScanner moves every one
    /// left over from an earlier process to a settled status at launch, so in
    /// this process they mean "the coordinator is on it" — or the scanner is.
    private func isInFlight(_ record: DictationRecord) -> Bool {
        if let active = activeSessionFolder(), record.belongs(to: active) { return true }
        guard let meta = SessionMeta.read(from: record.folderURL), meta.supportsUpdates else { return false }
        return meta.id.uuidString == record.id && meta.isInFlight
    }

    private func transcribe(
        _ meta: inout SessionMeta, cafURL: URL, context: DictationContext
    ) async throws {
        do {
            let result = try await transcription.transcribeSaved(meta, cafURL: cafURL, context: context)
            if let request = context.serviceRequest { onServiceReply?(request, .words) }
            meta.applyRecovered(result)
        } catch {
            if let request = context.serviceRequest, let reply = ServiceReply(rejection: error) {
                onServiceReply?(request, reply)
            }
            throw error
        }
    }

    private func readFailure(_ record: DictationRecord) -> RetryOutcome {
        if !FileManager.default.fileExists(atPath: record.folder) { return .deleted }
        if let meta = SessionMeta.read(from: record.folderURL), meta.id.uuidString != record.id { return .deleted }
        return .detailsUnavailable
    }

    private func writeFailure(in folder: URL) -> RetryOutcome {
        FileManager.default.fileExists(atPath: folder.path) ? .saveFailed : .deleted
    }

    /// A retry succeeds only when the words survive a reindex.
    private func finish(_ meta: SessionMeta, folder: URL) -> Bool {
        store.persistAndPurge(meta: meta, folder: folder, audioRetentionDays: audioRetentionDays())
    }

    private func fail(_ meta: inout SessionMeta, folder: URL, code: String, message: String?) {
        meta.status = .failed
        meta.errorCode = code
        meta.errorMessage = message
        store.persist(meta: meta, folder: folder)
    }

    /// Gemini's daily quotas reset at midnight Pacific.
    nonisolated static func isNewQuotaDay(since last: Date, now: Date) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        // Quota resets on Google's clock, so the zone is part of the rule, not
        // a local preference. Falling back to `.current` made the answer depend
        // on where the user is — and made the two platforms disagree, since the
        // C# port falls back to a fixed offset. A fixed -08:00 is the honest
        // fallback: it is what the zone is for most of the year, and it is the
        // same answer on every machine.
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")
            ?? TimeZone(secondsFromGMT: -8 * 3600)
            ?? .gmt
        return now > last && !calendar.isDate(last, inSameDayAs: now)
    }
}
