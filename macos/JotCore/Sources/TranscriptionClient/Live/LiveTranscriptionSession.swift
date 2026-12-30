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

/// The socket, behind a protocol so every failure mode in this file can be
/// exercised against a scripted fake with no network: setup timeout, mid-stream
/// drop, clean finish, server goAway, double-abort.
public protocol LiveTransport: AnyObject, Sendable {
    /// Also checked while waiting for the last reply, when there are no
    /// further writes to notice a revoked credential.
    var isAuthorized: Bool { get }
    func connect() async throws
    /// A binary frame.
    func send(_ data: Data) async throws
    /// A text frame. Defaults to the bytes as a binary frame, which is what a
    /// scripted fake needs; the real socket overrides it.
    func sendText(_ text: String) async throws
    func receive() async throws -> Data
    func close()
}

public extension LiveTransport {
    var isAuthorized: Bool { true }

    func sendText(_ text: String) async throws {
        try await send(Data(text.utf8))
    }

    func send(_ frame: LiveFrame) async throws {
        switch frame {
        case .binary(let data): try await send(data)
        case .text(let text): try await sendText(text)
        }
    }
}

/// How a live session ended. Only `.completed` may replace the real transcript,
/// and even then only after the caller has reconciled the byte count.
public enum LiveOutcome: Equatable, Sendable {
    /// Clean: setup completed, nothing dropped, activityEnd flushed, and the
    /// server declared the turn complete before the deadline.
    case completed(String)
    case cleared
    /// Anything else. The batch path over the CAF takes over; the words are on
    /// disk regardless. The string is for the log, never for the user.
    case unusable(String)
    /// We ended it: the user cancelled, or the dictation was discarded. Falls
    /// back like `.unusable` but is not live mode failing, so it is not counted.
    case cancelled
}

/// One live transcription session over one WebSocket.
///
/// The shape is dictated by two hard constraints:
///
/// 1. **The audio write queue must never wait for this.** `enqueue` is
///    `nonisolated`, takes no lock the socket holds, and cannot await. It appends
///    to a ring and signals; that is all.
///
/// 2. **`activityEnd` must never overtake the audio in front of it.** The server
///    finalizes on what it has received, so an end signal that jumps the queue
///    silently truncates the user's last words — precisely the tail that
///    `awaitTailBuffer` exists to rescue. Control items therefore travel *in
///    band*, through the same channel as the audio wakeups, and the send loop
///    drains the ring completely before it acts on one.
public actor LiveTranscriptionSession {

    struct FinishClock: Sendable {
        var now: @Sendable () -> ContinuousClock.Instant = { .now }
        var sleepUntil: @Sendable (ContinuousClock.Instant) async -> Void = {
            try? await Task.sleep(until: $0, clock: .continuous)
        }
    }

    private enum Command: Sendable {
        case pcmAvailable
        case endActivity
    }

    private var transport: LiveTransport?
    private var dialect: (any LiveDialect)?
    private let buildSession: (@Sendable () async -> (transport: LiveTransport, dialect: any LiveDialect))?
    public let ring: PCMRing

    private let commands: AsyncStream<Command>
    private let commandSink: AsyncStream<Command>.Continuation

    private var sendLoop: Task<Void, Never>?
    private var receiveLoop: Task<Void, Never>?

    private var finals: [String] = []
    private var accumulatedPartial: String = ""
    private var latestPartial: String = ""
    private var failure: String?
    private var didSetup = false
    /// Set the moment activityEnd goes to the wire, before the send returns, so a
    /// fast server reply cannot be judged "early" by losing a race with our own
    /// completion handler.
    private var activityEndSent = false
    private var activityEndFlushed = false
    /// The server's end-of-turn, received after activityEnd.
    private var turnEnded = false
    private let clock: FinishClock
    private var waitForInputUntil: ContinuousClock.Instant?
    private var closed = false
    /// We ended it — `abort()`, or `finish()` before the handshake landed — as
    /// opposed to the socket or the server failing. Only the latter is live
    /// mode's fault, and only the latter may be counted against it.
    private var abandoned = false

    /// Partials for the HUD. Separate from the outcome on purpose — nothing that
    /// arrives here is allowed to become the transcript.
    public let partials: AsyncStream<String>
    private let partialSink: AsyncStream<String>.Continuation

    /// Gemini's Live API.
    public init(transport: LiveTransport, setup: LiveSetup, ring: PCMRing = PCMRing()) {
        self.init(transport: transport, dialect: GeminiLiveDialect(setup: setup), ring: ring)
    }

    public init(transport: LiveTransport, dialect: any LiveDialect, ring: PCMRing = PCMRing()) {
        self.init(transport: transport, dialect: dialect, build: nil, ring: ring)
    }

    init(transport: LiveTransport, dialect: any LiveDialect, clock: FinishClock) {
        self.init(transport: transport, dialect: dialect, build: nil, ring: PCMRing(), clock: clock)
    }

    /// Defers constructing the transport and dialect until `start()`, so
    /// asynchronous inputs (like screen vocabulary hints) can resolve while
    /// audio already accumulates in `ring` — never delaying mic start.
    public init(
        ring: PCMRing = PCMRing(),
        build: @escaping @Sendable () async -> (transport: LiveTransport, dialect: any LiveDialect)
    ) {
        self.init(transport: nil, dialect: nil, build: build, ring: ring)
    }

    private init(
        transport: LiveTransport?,
        dialect: (any LiveDialect)?,
        build: (@Sendable () async -> (transport: LiveTransport, dialect: any LiveDialect))?,
        ring: PCMRing,
        clock: FinishClock = FinishClock()
    ) {
        self.clock = clock
        self.transport = transport
        self.dialect = dialect
        self.buildSession = build
        self.ring = ring
        // Control items must never be dropped, so this stream is unbounded — it
        // carries at most a handful of wakeups, not audio. The audio is in the
        // ring, which is the only thing with a drop policy.
        (self.commands, self.commandSink) = AsyncStream<Command>.makeStream(bufferingPolicy: .unbounded)
        (self.partials, self.partialSink) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    /// Called from the audio write queue. Must not block, must not await.
    public nonisolated func enqueue(_ pcm: Data) {
        ring.append(pcm)
        commandSink.yield(.pcmAvailable)
    }

    /// Connects, handshakes, and opens the pumps. Throws if the socket or the
    /// credential is refused — the caller falls back to the batch path.
    ///
    /// Throws `LiveError.abandoned` when WE ended the session while it was
    /// still handshaking — a tap too short to keep, Esc, a silence discard, a
    /// capture failure, or `finish` arriving first. That is not live failing,
    /// and counting it as one would let three quick taps switch live off.
    public func start(setupTimeout: TimeInterval = 5.0) async throws {
        // Abandoned before it began: never open a socket nobody will close.
        guard !closed else { throw LiveError.abandoned }
        if transport == nil || dialect == nil, let buildSession {
            let built = await buildSession()
            if closed {
                built.transport.close()
                throw LiveError.abandoned
            }
            self.transport = built.transport
            self.dialect = built.dialect
        }
        do {
            do {
                try await handshake(setupTimeout: setupTimeout)
            } catch LiveError.socketClosed(1007) {
                // Invalid setup (Gemini API errors, 2026-12-30). No PCM has
                // left the ring yet. Retry only once, without optional hints.
                guard !closed, !didSetup, let buildSession,
                      let gemini = dialect as? GeminiLiveDialect,
                      let setup = gemini.setup.withoutHints
                else { throw LiveError.socketClosed(1007) }
                transport?.close()
                let retry = await buildSession()
                guard !closed else { retry.transport.close(); throw LiveError.abandoned }
                transport = retry.transport
                dialect = GeminiLiveDialect(setup: setup)
                try await handshake(setupTimeout: setupTimeout)
            }
        } catch {
            let ours = abandoned
            close()
            if ours { throw LiveError.abandoned }
            // The coordinator logs handshake failures. Never pass along a
            // gateway URL, response body or transport error description.
            if isGemini, !(error is LiveError), !(error is CancellationError),
               (error as? TranscriptionError) != .auth {
                throw LiveError.refused("Gemini live connection failed")
            }
            throw error
        }
    }

    private func handshake(setupTimeout: TimeInterval) async throws {
        guard let transport, let dialect else { throw LiveError.abandoned }
        try await transport.connect()
        for frame in dialect.openingFrames() {
            try await transport.send(frame)
        }

        // Wait for setupComplete before streaming. Audio arriving meanwhile is
        // already accumulating in the ring, so nothing is lost by waiting.
        //
        // Every receive is raced against the clock. Checking the deadline only
        // between receives would not bound anything: a socket that connects and
        // then says nothing — a proxy holding the upgrade, a server that accepted
        // the TCP connection and stalled — parks here for the transport's own
        // 30s timeout, and dictation cannot fall back to the batch path until
        // this returns. The bound has to be on the wait itself.
        let deadline = Date().addingTimeInterval(setupTimeout)
        while !didSetup, Date() < deadline {
            // Every await below is a point where abort() or finish() may have run.
            guard !closed else { throw LiveError.abandoned }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            let frame = try await Self.receive(from: transport, within: remaining)
            for reply in dialect.handshakeReply(to: frame) {
                try await transport.send(reply)
            }
            for event in dialect.decode(frame) {
                switch event {
                case .setupComplete:
                    didSetup = true
                case .failed(let why):
                    throw LiveError.refused(why)
                default:
                    continue
                }
            }
            if didSetup { break }
        }
        guard !closed else { throw LiveError.abandoned }
        guard didSetup else { throw LiveError.setupTimedOut }

        for frame in dialect.turnStartFrames() {
            try await transport.send(frame)
        }
        // The last await before streaming: a session closed while it was in
        // flight must not start pumps over a dead socket.
        guard !closed else { throw LiveError.abandoned }
        startPumps()
    }

    /// Races a receive against a deadline. Returns the frame, or throws
    /// `LiveError.setupTimedOut` — either way it returns *promptly*, which is the
    /// whole point: the caller's fallback cannot start until this does.
    ///
    /// Cancelling the losing child is not enough to end the race.
    /// `URLSessionWebSocketTask.receive()` does not observe Task cancellation,
    /// and a task group cannot return until every child has, so a timeout that
    /// only cancelled would still sit out the very stall it exists to bound.
    /// Closing the socket is what makes that receive return.
    private static func receive(from transport: LiveTransport, within seconds: TimeInterval) async throws -> Data {
        try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask { try await transport.receive() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                throw LiveError.setupTimedOut
            }
            defer { group.cancelAll() }
            do {
                guard let first = try await group.next() else { throw LiveError.setupTimedOut }
                return first
            } catch {
                transport.close()
                throw error
            }
        }
    }

    private func startPumps() {
        receiveLoop = Task { [weak self] in await self?.runReceiveLoop() }
        sendLoop = Task { [weak self] in await self?.runSendLoop() }
    }

    private func runSendLoop() async {
        guard let transport, let dialect else { return }
        for await command in commands {
            if closed { return }
            // Drain the ring FIRST, on every command. This is what keeps
            // activityEnd behind the audio it must not overtake.
            for chunk in ring.drain() {
                do {
                    try await transport.send(dialect.audioFrame(chunk))
                    ring.markAccepted(chunk.count)
                } catch {
                    recordFailure(isGemini ? "send failed" : "send failed: \(error)")
                    return
                }
            }
            if case .endActivity = command {
                activityEndSent = true
                do {
                    for frame in dialect.turnEndFrames() {
                        try await transport.send(frame)
                    }
                    activityEndFlushed = true
                } catch {
                    // A reply may beat the send continuation. Only late receive
                    // errors are harmless once the server has ended its turn.
                    recordFailure(isGemini ? "activityEnd failed" : "activityEnd failed: \(error)")
                }
                return
            }
        }
    }

    private func runReceiveLoop() async {
        guard let transport, let dialect else { return }
        while !closed {
            do {
                let frame = try await transport.receive()
                // Every event in the frame, in order — a frame that carries a
                // final and an interim must deliver both.
                for event in dialect.decode(frame) {
                    switch event {
                    case .partialDelta(let chunk):
                        accumulatedPartial += chunk
                        latestPartial = ""
                        let preview = accumulatedPartial.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !preview.isEmpty { partialSink.yield(preview) }
                    case .partial(let text):
                        latestPartial = text
                        let preview = (accumulatedPartial + latestPartial)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !preview.isEmpty { partialSink.yield(preview) }
                    case .final(let text):
                        finals.append(text)
                        accumulatedPartial = ""
                        latestPartial = ""
                        if turnEnded, isGemini {
                            waitForInputUntil = clock.now() + TimeoutPolicy.geminiInputGrace
                        }
                    case .turnPending:
                        // A generation flag may already have started grace.
                        // Only a new completion can restart it, and the
                        // original finish deadline still applies.
                        turnEnded = false
                        waitForInputUntil = nil
                    case .turnComplete:
                        // Only an end-of-turn for OUR activityEnd counts. One that
                        // arrives earlier ends some other turn, and taking it
                        // would accept the finals before the user stopped talking.
                        guard activityEndSent, !turnEnded else { continue }
                        turnEnded = true
                        // Gemini Live API reference, BidiGenerateContentServerContent
                        // (2026-12-30). Input transcription has no ordering guarantee.
                        // A final alongside the flag can still be a prefix.
                        // This bounds the wait, not the server's possible lateness.
                        if isGemini {
                            waitForInputUntil = clock.now() + TimeoutPolicy.geminiInputGrace
                        }
                    case .goAway:
                        // Live session management, 2026-12-25. A drain
                        // warning can precede the final for our ended turn.
                        if activityEndSent { continue }
                        recordFailure("server sent goAway")
                        return
                    case .failed(let why):
                        // A malformed Gemini final during grace disqualifies
                        // even a turn that appeared complete.
                        if isGemini || !turnEnded { recordFailure(why) }
                        return
                    case .setupComplete:
                        continue
                    }
                }
            } catch {
                // A disconnect after completion doesn't invalidate the text.
                if !closed, !turnEnded {
                    recordFailure(isGemini ? "receive failed" : "receive failed: \(error)")
                }
                return
            }
        }
    }

    private func recordFailure(_ why: String) {
        if failure == nil { failure = why }
    }

    /// Ends the turn and waits for the server's last word.
    ///
    /// Called only after `AudioCaptureEngine.stop()` has returned, because audio
    /// keeps arriving through the tail drain and the trailing-capture window —
    /// key-up is not the end of speech.
    ///
    /// Every return closes the socket. One left open is not harmless: a
    /// handshake that lands after this has given up would go on to stream — and
    /// bill — the whole recording in parallel with the upload, and paint its
    /// partials over the processing pill.
    ///
    /// The waits poll rather than sleep through, and stop at once when the
    /// caller's task is cancelled or the session is aborted. A cancelled task
    /// makes `Task.sleep` return immediately, so a loop that only watched the
    /// clock would spin flat out until its deadline — and then report the
    /// user's own Esc as live mode failing.
    public func finish(deadline: TimeInterval = TimeoutPolicy.liveFinal) async -> LiveOutcome {
        // Swift ContinuousClock (2026-12-25) includes sleep and ignores wall-clock changes.
        let expiry = clock.now() + .seconds(deadline)
        if abandoned { return .cancelled }
        guard didSetup else {
            // Let go while still connecting: nothing went wrong with live mode,
            // and counting it paused live for half an hour after three quick
            // dictations. A handshake that really failed was counted by `start`.
            abandoned = true
            close()
            return .cancelled
        }
        if let failure { close(); return .unusable(failure) }

        commandSink.yield(.endActivity)
        commandSink.finish()

        // The end send and the final reply can land in either order. A turn
        // can contain several finals, so the first final alone is only a prefix.
        while failure == nil, !closed, !Task.isCancelled, transport?.isAuthorized == true {
            let now = clock.now()
            guard now < expiry else { break }
            if activityEndFlushed, turnEnded, waitForInputUntil.map({ $0 <= now }) ?? true { break }
            let poll = now + .milliseconds(activityEndFlushed ? 30 : 20)
            await clock.sleepUntil(min(poll, expiry))
        }
        let cancelled = abandoned || Task.isCancelled
        let authorized = transport?.isAuthorized == true
        close()

        if cancelled { return .cancelled }
        guard authorized else { return .unusable("live authorization changed") }
        if let failure { return .unusable(failure) }
        guard activityEndFlushed else { return .unusable("activityEnd never flushed") }
        guard turnEnded, clock.now() < expiry else { return .unusable("no final transcript before deadline: turn never completed") }
        if ring.didDrop { return .unusable("dropped \(ring.droppedChunks) chunks — stream is truncated") }

        let joined = dialect?.joinFinals(finals) ?? LiveProtocol.joinFinals(finals)
        // An explicit empty SMART replacement clears the document. An
        // absent final is still a broken stream (live-transcribe, 2026-12-25).
        if (dialect as? GeminiLiveDialect)?.setup.smart == true, finals.last == "" { return .cleared }
        guard !joined.isEmpty else { return .unusable("final transcript was empty") }
        return .completed(joined)
    }

    /// Tear down without waiting. Idempotent — every path that abandons a session
    /// calls this, including several that run before `start` ever completed.
    public func abort() {
        abandoned = true
        close()
    }

    private func close() {
        guard !closed else { return }
        closed = true
        sendLoop?.cancel()
        receiveLoop?.cancel()
        commandSink.finish()
        partialSink.finish()
        transport?.close()
    }

    var isGemini: Bool { dialect is GeminiLiveDialect }

    /// Whether the handshake ever completed — the line between "never opened"
    /// and "opened, then failed" for the Settings footer.
    public var setupCompleted: Bool { didSetup }

    /// Bytes the socket accepted, for reconciliation against `framesWritten * 2`.
    public var acceptedBytes: Int64 { ring.acceptedBytes }
}

public enum LiveError: Error, Equatable {
    case socketClosed(Int)
    case refused(String)
    case setupTimedOut
    /// The session was ended by us while still handshaking. Not a failure.
    case abandoned
}
