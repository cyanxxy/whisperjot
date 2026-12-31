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

@preconcurrency import AVFoundation
import Synchronization
import XCTest
@testable import JotCore

/// A microphone that opens silent loses whatever was said into it.
///
/// Each graph answers inside `start()`, before the engine arms that graph's
/// deadline. A slow machine therefore cannot turn a sounding microphone into a
/// silent one, and only silent graphs wait for a deadline.
@MainActor
final class OpeningAudioTests: RetryFixture {

    // MARK: - The engine reports the restart

    /// Every order of route changes and silent starts within both limits,
    /// ending in sound or in the engine giving up. The restart model
    /// (`verification/watchdog/check.py`) explores the same words.
    func testARestartBeforeTheFirstSavedFrameIsReportedExactlyWhenTheWatchdogCausedIt() async throws {
        var words: [[OpeningGraph.Act]] = [[]]
        var frontier = words
        while !frontier.isEmpty {
            frontier = frontier.flatMap { word -> [[OpeningGraph.Act]] in
                var next: [[OpeningGraph.Act]] = []
                if word.filter({ $0 == .routeChange }).count < 5 { next.append(word + [.routeChange]) }
                if word.filter({ $0 == .silent }).count < 2 { next.append(word + [.silent]) }
                return next
            }
            words += frontier
        }
        XCTAssertEqual(words.count, 83)

        let root = self.root!
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, word) in words.enumerated() {
                group.addTask {
                    let result = try await Self.capture(word + [.sound], to: root.appendingPathComponent("\(index).caf"))
                    let restarted = word.contains(.silent)
                    XCTAssertEqual(result.framesWritten, Int64(OpeningGraph.said.count), "\(word)")
                    XCTAssertEqual(result.restartedBeforeAudio, restarted, "\(word)")
                    XCTAssertFalse(result.lostOpeningAudio, "no buffer was refused: \(word)")
                    // Zero still means a route change and nothing else.
                    XCTAssertEqual(result.gapMarkers.count, word.filter { $0 == .routeChange }.count, "\(word)")
                    XCTAssertTrue(result.gapMarkers.allSatisfy { $0 == 0 }, "\(word)")
                    // The verdict belongs to the cue, not to the engine.
                    XCTAssertEqual(result.lostOpening(cueWaitedForAudio: false), restarted, "\(word)")
                    XCTAssertFalse(result.lostOpening(cueWaitedForAudio: true), "\(word)")
                }
            }
            try await group.waitForAll()
        }
    }

    func testAMicrophoneThatNeverOpensStillGivesUpAfterTwoRestarts() async throws {
        let graphs = OpeningGraphs([.silent])
        let engine = graphs.engine()
        let died = Mutex(0)
        engine.onEngineDied = { _ in died.withLock { $0 += 1 } }
        try engine.start(writingTo: root.appendingPathComponent("never.caf"), pcmSink: nil)
        try await Self.wait("the engine gives up") { died.withLock { $0 } > 0 }
        let result = await engine.stop()
        XCTAssertEqual(graphs.started, 3)
        XCTAssertEqual(result.framesWritten, 0)
        XCTAssertTrue(result.gapMarkers.isEmpty)
    }

    func testABufferAfterStartReturnsIsNotARestart() async throws {
        let graphs = OpeningGraphs([.silent])
        let engine = graphs.engine(firstBufferDeadline: 0.5)
        try engine.start(writingTo: root.appendingPathComponent("late.caf"), pcmSink: nil)
        graphs.last?.speak()
        try await Task.sleep(for: .milliseconds(650))
        let result = await engine.stop()
        XCTAssertEqual(graphs.started, 1)
        XCTAssertFalse(result.restartedBeforeAudio)
        XCTAssertEqual(result.framesWritten, Int64(OpeningGraph.said.count))
    }

    func testStoppingBeforeTheDeadlineIsNotARestart() async throws {
        let graphs = OpeningGraphs([.silent])
        let engine = graphs.engine(firstBufferDeadline: 0.3)
        try engine.start(writingTo: root.appendingPathComponent("stopped.caf"), pcmSink: nil)
        let result = await engine.stop()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(graphs.started, 1)
        XCTAssertFalse(result.restartedBeforeAudio)
        XCTAssertEqual(result.framesWritten, 0)
    }

    /// With audio already saved the hole is in the middle, and the gap marker
    /// that has always recorded it is enough.
    func testASilentRestartAfterSavedAudioIsAGapNotALostOpening() async throws {
        let result = try await Self.capture([.soundThenRouteChange, .silent, .sound], to: root.appendingPathComponent("middle.caf"))
        XCTAssertFalse(result.restartedBeforeAudio)
        XCTAssertFalse(result.lostOpening(cueWaitedForAudio: false))
        XCTAssertFalse(result.gapMarkers.isEmpty)
        XCTAssertTrue(result.gapMarkers.allSatisfy { $0 > 0 })
    }

    /// One engine records many dictations; the last one's restart is not the next one's.
    func testTheNextRecordingStartsClean() async throws {
        let graphs = OpeningGraphs([.silent, .sound])
        let engine = graphs.engine()
        try engine.start(writingTo: root.appendingPathComponent("first.caf"), pcmSink: nil)
        try await Self.wait("the restart") { graphs.finished }
        let first = await engine.stop()
        try engine.start(writingTo: root.appendingPathComponent("second.caf"), pcmSink: nil)
        let second = await engine.stop()
        XCTAssertTrue(first.restartedBeforeAudio)
        XCTAssertFalse(second.restartedBeforeAudio)
    }

    // MARK: - Whole dictations

    func testASilentFirstStartDeliversTheRestWithANoticeAndNoReturn() async throws {
        for silences in 1...2 {
            let d = try await dictate(Array(repeating: .silent, count: silences) + [.sound])
            try expectDelivered(d, notice: [.microphoneDroppedOut])
        }
    }

    func testAMicrophoneThatOpensAtOncePressesReturn() async throws {
        try expectDelivered(try await dictate([.sound]), notice: [])
    }

    func testARouteChangeBeforeTheFirstSoundIsHarmlessUnlessTheNewMicrophoneIsSilent() async throws {
        try expectDelivered(try await dictate([.routeChange, .sound]), notice: [])
        try expectDelivered(try await dictate([.routeChange, .silent, .sound]), notice: [.microphoneDroppedOut])
    }

    func testAHeadsetWhoseCueWaitedLostNothing() async throws {
        try expectDelivered(try await dictate([.silent, .sound], cueWaits: true), notice: [])
    }

    /// A headset connecting mid-hold changes what the transport says, not what
    /// the user was told at key-down.
    func testTheTransportAfterKeyDownChangesNothing() async throws {
        for atKeyDown in [false, true] {
            var transport = atKeyDown
            var asked = 0
            let d = try await dictate([.silent, .sound], cueWaits: { asked += 1; return transport }, afterKeyDown: { transport.toggle() })
            XCTAssertEqual(asked, 1, "the cue is decided once")
            XCTAssertEqual(d.cueWaited, atKeyDown)
            try expectDelivered(d, notice: atKeyDown ? [] : [.microphoneDroppedOut])
        }
    }

    func testALiveResultIsJudgedLikeABatchResult() async throws {
        try expectDelivered(try await dictate([.silent, .sound], live: true), notice: [.microphoneDroppedOut])
        try expectDelivered(try await dictate([.sound], live: true), notice: [])
    }

    /// Either notice prevents Return. Only a Retry of a partial answer can help.
    func testAPartialResultKeepsItsOwnNotice() async throws {
        try expectDelivered(try await dictate([.silent, .sound], partial: true), notice: [.modelStoppedEarly])
    }

    /// The hold is shorter than `blipHoldThreshold`: the built-in watchdog
    /// fires at 0.6 s, so a real loss fits inside an "accidental" press.
    func testALostOpeningFollowedByNothingUsableIsTheMicrophonesFault() async throws {
        let quiet = Speech.hum(seconds: 1.2).map { $0 / 32 }
        let rests: [(String, [Int16])] = [
            ("too short", Array(OpeningGraph.said.prefix(3_200))),
            ("too quiet", quiet),
            ("flat", Speech.hum(seconds: 1.2)),
        ]
        for (what, samples) in rests {
            let lost = try await dictate([.silent, .sound], saying: samples, heldFor: 0.7)
            XCTAssertEqual(lost.state, .failed(.noAudio), what)
            XCTAssertNil(lost.inserted, what)
            let heard = try await dictate([.sound], saying: samples, heldFor: 0.7)
            XCTAssertEqual(heard.state, .done(.silent), what)
            let waited = try await dictate([.silent, .sound], saying: samples, heldFor: 0.7, cueWaits: true)
            XCTAssertEqual(waited.state, .done(.silent), what)
        }
    }

    // MARK: - Driving

    private struct Dictation {
        var state: DictationState
        var inserted: String?
        var submitted: Bool?
        var notices: [DictationCoordinator.MissingWords]
        var cueWaited: Bool
        var saved: [Int16]
        var streamed: [Int16]
        var batches: Int
    }

    private final class Batch: TranscriptionServicing {
        let partial: Bool
        let calls = Mutex(0)
        init(partial: Bool) { self.partial = partial }
        func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
            calls.withLock { $0 += 1 }
            return TranscriptionResult(rawTranscript: "the rest", cleanedTranscript: "the rest", modelID: "test", isPartial: partial)
        }
    }

    private final class Live: LiveTranscribing {
        let heard = Mutex(Data())
        let partials = AsyncStream<String> { $0.finish() }
        func begin() async throws {}
        func enqueue(_ pcm: Data) { heard.withLock { $0.append(pcm) } }
        func finish(deadline: TimeInterval, framesWritten: Int64) async -> TranscriptionResult? {
            guard heard.withLock({ $0.count }) == Int(framesWritten) * 2 else { return nil }
            return TranscriptionResult(rawTranscript: "the rest", cleanedTranscript: "the rest", modelID: "live")
        }
        func abort() async {}
    }

    private func dictate(
        _ acts: [OpeningGraph.Act], saying samples: [Int16] = OpeningGraph.said, heldFor: TimeInterval = 2,
        cueWaits: Bool = false, live: Bool = false, partial: Bool = false
    ) async throws -> Dictation {
        try await dictate(acts, saying: samples, heldFor: heldFor, cueWaits: { cueWaits }, live: live, partial: partial)
    }

    private func dictate(
        _ acts: [OpeningGraph.Act], saying samples: [Int16] = OpeningGraph.said, heldFor: TimeInterval = 2,
        cueWaits: @escaping @MainActor () -> Bool, live: Bool = false, partial: Bool = false,
        afterKeyDown: () -> Void = {}
    ) async throws -> Dictation {
        let graphs = OpeningGraphs(acts, saying: samples)
        let inserter = DictationCoordinatorTests.FakeInserter()
        let batch = Batch(partial: partial)
        let stream = Live()
        let pressedAt = Date()
        var held: TimeInterval = 0
        var notices: [DictationCoordinator.MissingWords] = []
        var saved: [Int16] = []
        inserter.during = {
            // Read while the session is still on disk, whatever retention does next.
            guard let folder = FileLayout.sessionFolders().max(by: { $0.path < $1.path }) else { return }
            saved = (try? Self.samples(of: FileLayout.audioCAF(in: folder))) ?? []
        }
        let coordinator = DictationCoordinator(
            audioFactory: { graphs.engine() }, transcription: batch, insertion: inserter,
            now: { pressedAt.addingTimeInterval(held) },
            noiseHandlingEnabled: { true }, currentProvider: { .parakeet }, couldHaveBeenSaid: { _ in true },
            secureInputActive: { false }, cueWaitsForAudio: cueWaits,
            makeLiveSession: { _, _ in live ? stream : nil }
        )
        coordinator.onWordsMissing = { notices.append($0) }
        for folder in FileLayout.sessionFolders() { try? FileManager.default.removeItem(at: folder) }
        XCTAssertTrue(coordinator.handle(.begin))
        let cueWaited = coordinator.cueWaitsForAudio
        afterKeyDown()
        held = heldFor
        try await Self.wait("the microphone has spoken") { graphs.finished }
        // The room estimate needs the levels the engine posted to the main actor.
        try await Task.sleep(for: .milliseconds(50))
        coordinator.handle(.finalize)
        try await Self.wait("the dictation ends") { coordinator.state.isTerminal }
        return Dictation(
            state: coordinator.state, inserted: inserter.insertedText, submitted: inserter.allowedSubmit,
            notices: notices, cueWaited: cueWaited, saved: saved,
            streamed: stream.heard.withLock { data in data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) } },
            batches: batch.calls.withLock { $0 }
        )
    }

    private func expectDelivered(
        _ d: Dictation, notice: [DictationCoordinator.MissingWords], file: StaticString = #filePath, line: UInt = #line
    ) throws {
        XCTAssertEqual(d.state, .done(.inserted), file: file, line: line)
        XCTAssertEqual(d.inserted, "the rest", file: file, line: line)
        XCTAssertEqual(d.notices, notice, file: file, line: line)
        XCTAssertEqual(d.submitted, notice.isEmpty, "Return follows only a whole dictation", file: file, line: line)
        XCTAssertTrue(d.saved == OpeningGraph.said, "the recording is what was said after the restart", file: file, line: line)
        if !d.streamed.isEmpty {
            XCTAssertEqual(d.batches, 0, file: file, line: line)
            XCTAssertTrue(d.streamed == OpeningGraph.said, file: file, line: line)
        }
    }

    private nonisolated static func capture(_ acts: [OpeningGraph.Act], to url: URL) async throws -> AudioCaptureResult {
        let graphs = OpeningGraphs(acts)
        let engine = graphs.engine()
        try engine.start(writingTo: url, pcmSink: nil)
        try await wait("\(acts)") { graphs.finished }
        return await engine.stop()
    }

    private static func wait(
        _ what: String, isolation: isolated (any Actor)? = #isolation, _ condition: () -> Bool
    ) async throws {
        let limit = ContinuousClock.now.advanced(by: .seconds(15))
        while !condition() {
            guard ContinuousClock.now < limit else { return XCTFail("timed out waiting until \(what)") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private static func samples(of url: URL) throws -> [Int16] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else { return [] }
        try file.read(into: buffer)
        guard let channel = buffer.int16ChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength)))
    }
}

/// Hands the engine one graph per start, in order; the last act repeats.
private final class OpeningGraphs: Sendable {
    private struct State { var made: [OpeningGraph] = [] }
    private let state = Mutex(State())
    private let acts: [OpeningGraph.Act]
    private let samples: [Int16]

    init(_ acts: [OpeningGraph.Act], saying samples: [Int16] = OpeningGraph.said) {
        self.acts = acts
        self.samples = samples
    }

    func engine(firstBufferDeadline: TimeInterval = 0.01) -> AudioCaptureEngine {
        AudioCaptureEngine(makeGraph: { self.next() }, stallAfter: 60, firstBufferDeadline: firstBufferDeadline)
    }

    private func next() -> OpeningGraph {
        state.withLock {
            let graph = OpeningGraph(acts[min($0.made.count, acts.count - 1)], samples: samples)
            $0.made.append(graph)
            return graph
        }
    }

    var last: OpeningGraph? { state.withLock { $0.made.last } }
    var started: Int { state.withLock { $0.made.filter(\.didStart).count } }
    var finished: Bool { started >= acts.count }
}

private final class OpeningGraph: CaptureGraph {
    enum Act: Sendable { case sound, soundThenRouteChange, routeChange, silent }

    static let said = Speech.samples(seconds: 1.2)

    private struct State {
        var running = false
        var didStart = false
        var deliver: (@Sendable (AVAudioPCMBuffer) -> Void)?
    }
    private let state = Mutex(State())
    private let act: Act
    private let samples: [Int16]
    private let source = NSObject()
    let hardwareFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!

    init(_ act: Act, samples: [Int16]) {
        self.act = act
        self.samples = samples
    }

    var isRunning: Bool { state.withLock { $0.running } }
    var didStart: Bool { state.withLock { $0.didStart } }
    var notificationSource: AnyObject { source }
    func prepare() {}
    func installTap(format: AVAudioFormat, deliver: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        state.withLock { $0.deliver = deliver }
    }
    func stop() { state.withLock { $0.running = false; $0.deliver = nil } }

    func start() throws {
        state.withLock { $0.running = true }
        if act == .sound || act == .soundThenRouteChange { speak() }
        // AVAudioEngineConfigurationChange (Apple, 2026-12-31): the engine has
        // already stopped when this is posted.
        if act == .routeChange || act == .soundThenRouteChange {
            state.withLock { $0.running = false }
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: source)
        }
        state.withLock { $0.didStart = true }
    }

    func speak() {
        guard let deliver = state.withLock({ $0.deliver }) else { return }
        for start in stride(from: 0, to: samples.count, by: 1_600) {
            let part = samples[start..<min(start + 1_600, samples.count)]
            guard let buffer = AVAudioPCMBuffer(pcmFormat: hardwareFormat, frameCapacity: AVAudioFrameCount(part.count)),
                  let channel = buffer.int16ChannelData else { return }
            buffer.frameLength = AVAudioFrameCount(part.count)
            for (offset, sample) in part.enumerated() { channel[0][offset] = sample }
            deliver(buffer)
        }
    }
}
