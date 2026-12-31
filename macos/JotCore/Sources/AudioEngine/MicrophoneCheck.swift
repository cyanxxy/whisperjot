// Copyright 2026 Mansour Damanpak
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import CoreAudio
import Observation

/// Setup only needs a signal meter. Neither a recording nor a transcription
/// session should exist just because someone opened the microphone screen.
private actor CheckMeter {
    private var graph: (any CaptureGraph)?
    private let makeGraph: @Sendable () -> any CaptureGraph

    init(makeGraph: @escaping @Sendable () -> any CaptureGraph) {
        self.makeGraph = makeGraph
    }

    func open() throws -> AsyncStream<Float> {
        try Task.checkCancellation()
        let input = makeGraph()
        let format = input.hardwareFormat
        // Apple AVAudioEngine.inputNode and start(), 2026-12-30. A route
        // handoff can temporarily expose an input with no channels or rate.
        guard format.channelCount > 0, format.sampleRate > 0 else {
            throw AudioCaptureEngine.CaptureError.noInputDevice
        }
        let (levels, sink) = AsyncStream<Float>.makeStream(bufferingPolicy: .bufferingNewest(8))
        try input.installTap(format: format) { buffer in
            guard let rms = AudioCaptureEngine.meanSquareRoot(of: buffer) else { return }
            sink.yield(AudioLevelCurve.level(fromRMS: rms))
        }
        do {
            input.prepare()
            try Task.checkCancellation()
            try input.start()
            graph = input
            return levels
        } catch {
            input.stop()
            throw error
        }
    }

    func close() {
        graph?.stop()
        graph = nil
    }
}

@MainActor
@Observable
public final class MicrophoneCheck {
    public enum Phase: Equatable {
        case idle, starting, listening, quiet, receiving, heard
        case failed(String)
    }

    public private(set) var phase: Phase = .idle
    public private(set) var level: Float = 0
    public private(set) var inputs: [AudioInputDevices.Device] = []
    public private(set) var selectedInput: AudioDeviceID?
    public private(set) var isActive = false {
        didSet { if isActive != oldValue { onActivity(isActive) } }
    }
    public var inputName: String? { inputs.first { $0.id == selectedInput }?.name }

    private let meter: CheckMeter
    private let devices: () -> [AudioInputDevices.Device]
    private let current: () -> AudioDeviceID?
    private let select: (AudioDeviceID) -> Bool
    private let canStart: () -> Bool
    private let onActivity: (Bool) -> Void
    private let pause: (Duration) async throws -> Void
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private(set) var generation = 0
    @ObservationIgnored private(set) var openedInput: AudioDeviceID?
    private var ticks = 0

    public convenience init(canStart: @escaping @MainActor () -> Bool, onActivity: @escaping @MainActor (Bool) -> Void) {
        self.init(makeGraph: { MicrophoneGraph() }, devices: AudioInputDevices.list,
                  current: AudioInputDevices.currentDefaultID, select: AudioInputDevices.setDefault,
                  canStart: canStart, onActivity: onActivity, pause: { try await Task.sleep(for: $0) })
    }

    init(makeGraph: @escaping @Sendable () -> any CaptureGraph,
         devices: @escaping () -> [AudioInputDevices.Device], current: @escaping () -> AudioDeviceID?,
         select: @escaping (AudioDeviceID) -> Bool, canStart: @escaping () -> Bool,
         onActivity: @escaping (Bool) -> Void = { _ in }, pause: @escaping (Duration) async throws -> Void) {
        meter = CheckMeter(makeGraph: makeGraph)
        self.devices = devices
        self.current = current
        self.select = select
        self.canStart = canStart
        self.onActivity = onActivity
        self.pause = pause
    }

    public func start() { restart(choosing: nil) }

    public func choose(_ id: AudioDeviceID) {
        guard phase != .idle, inputs.contains(where: { $0.id == id }) else { return }
        restart(choosing: id)
    }

    /// The setter's return value alone cannot confirm a change. Always
    /// display the system's actual selection, including on an external switch.
    public func refreshInputs() {
        guard phase != .idle else { return }
        let previous = selectedInput
        readInputs()
        // A completed check belongs to the result screen. Only Test Again
        // or choosing a microphone explicitly can take the route back.
        guard phase != .heard else { return }
        // An open graph may still be waiting for its first buffer. Only
        // suppress notifications while the requested route is settling.
        if let openedInput {
            if selectedInput != openedInput { start() }
        } else if phase != .starting, selectedInput != previous {
            start()
        }
    }

    private func readInputs() {
        inputs = devices()
        let id = current()
        selectedInput = inputs.first { $0.id == id }?.id
    }

    private func retire() -> Task<Void, Never>? {
        generation &+= 1
        openedInput = nil
        operation?.cancel()
        return operation
    }

    private func restart(choosing id: AudioDeviceID?) {
        guard canStart() else {
            if !isActive { phase = .failed("Finish your current dictation, then try again.") }
            return
        }
        let previous = retire()
        let attempt = generation
        phase = .starting
        level = 0
        ticks = 0
        isActive = true
        readInputs()
        // Stop the previous tap before changing the system route. A third
        // click must also wait for the first stop even if it cancels the second.
        operation = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self else { return }
            await self.run(choosing: id)
            guard self.generation == attempt else { return }
            self.openedInput = nil
            self.isActive = false
        }
    }

    public func stop() {
        guard phase != .idle else { return }
        phase = .idle
        level = 0
        let previous = retire()
        operation = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            self?.isActive = false
        }
    }

    private func run(choosing requested: AudioDeviceID?) async {
        if let requested, current() != requested, !select(requested) {
            readInputs()
            phase = .failed("Your Mac couldn’t switch microphones. Check the connection or choose another input.")
            return
        }
        // AudioObjectSetPropertyData (Apple, 2026-12-30) is asynchronous.
        // On a Bluetooth-to-built-in switch we observed a zero-channel
        // format for about 300 ms. Bound retries to two seconds in total.
        for delay in [0, 100, 250, 550, 1100] {
            if delay > 0 {
                do { try await pause(.milliseconds(delay)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            readInputs()
            guard let id = selectedInput, requested == nil || id == requested else { continue }
            do {
                let levels = try await meter.open()
                if !Task.isCancelled, current() == id {
                    openedInput = id
                    await monitor(levels)
                    await meter.close()
                    return
                }
                await meter.close()
            } catch {
                guard !Task.isCancelled else { return }
                Log.audio.warning("Mic check start failed on attempt after \(delay) ms: \(error)")
            }
        }
        guard !Task.isCancelled else { return }
        readInputs()
        if let requested, requested != selectedInput {
            phase = .failed("Your Mac didn’t switch inputs. Choose another microphone or try again.")
        } else if selectedInput == nil {
            phase = .failed("No microphone is available. Connect one and try again.")
        } else {
            phase = .failed("Couldn’t start \(inputName ?? "the microphone"). Try again or choose another input.")
        }
    }

    private func monitor(_ levels: AsyncStream<Float>) async {
        let watchdog = Task { [weak self, generation] in
            var previous = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.checkSignal(since: previous, generation: generation)
                previous = self.ticks
            }
        }
        defer { watchdog.cancel() }
        var speechFrames = 0
        for await sample in levels {
            guard !Task.isCancelled else { return }
            level = sample
            ticks += 1
            if phase == .starting { phase = .listening }
            if sample >= 0.06 { phase = .receiving }
            // Count actual buffers, including identical levels. SwiftUI can
            // coalesce view updates and does not report equal values twice.
            speechFrames = sample > 0.18 ? speechFrames + 1 : max(0, speechFrames - 1)
            if speechFrames >= 7 {
                phase = .heard
                return
            }
        }
    }

    func checkSignal(since previous: Int, generation: Int) {
        guard generation == self.generation, openedInput != nil else { return }
        if ticks == previous {
            phase = .failed("No audio is reaching the app. Check your input or try again.")
            operation?.cancel()
        } else if phase == .listening {
            phase = .quiet
        }
    }
}
