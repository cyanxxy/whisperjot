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

/// The part of `AVAudioEngine` the recorder drives. `AudioCaptureEngine` owns
/// everything above it — conversion, the CAF, restarts, the tail drain — and the
/// end-to-end tests replace only this, with a scripted microphone.
///
/// Used from the recorder's write queue alone, except the tap callback, which
/// arrives on the audio thread.
protocol CaptureGraph: AnyObject, Sendable {
    var isRunning: Bool { get }
    /// The format the hardware delivers; zero rate or channels means no input device.
    var hardwareFormat: AVAudioFormat { get }
    /// The object `.AVAudioEngineConfigurationChange` is posted for.
    var notificationSource: AnyObject { get }
    func installTap(format: AVAudioFormat, deliver: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws
    func prepare()
    func start() throws
    /// Removes the tap and stops: once it returns, nothing more is delivered.
    func stop()
}

/// The real microphone: the system default input through `AVAudioEngine`.
final class MicrophoneGraph: CaptureGraph {
    private let engine = AVAudioEngine()

    var isRunning: Bool { engine.isRunning }
    var hardwareFormat: AVAudioFormat { engine.inputNode.outputFormat(forBus: 0) }
    var notificationSource: AnyObject { engine }

    /// A REQUEST: AVAudioNode documents the supported range as [100, 400] ms, so
    /// 1024 frames is silently clamped and buffers really arrive at ~10 Hz
    /// (docs/design/latency-audit-2026-08-19.md:53). Every threshold that watches
    /// this stream has ~100 ms of resolution, no more.
    private static let requestedFrames: AVAudioFrameCount = 1024

    func installTap(format: AVAudioFormat, deliver: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        if #available(macOS 27.0, *) {
            // `installTap(onBus:…)` is deprecated in macOS 27 in favour of
            // `installAudioTap(…tapProvider:)`, checked in MacOSX27.2.sdk on
            // 2026-12-04.
            try engine.inputNode.installAudioTap(onBus: 0, bufferSize: Self.requestedFrames, format: format) { buffer, _ in
                deliver(AVAudioPCMBuffer(copying: buffer))
            }
        } else {
            engine.inputNode.installTap(onBus: 0, bufferSize: Self.requestedFrames, format: format) { buffer, _ in
                deliver(buffer)
            }
        }
    }

    func prepare() { engine.prepare() }
    func start() throws { try engine.start() }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}
