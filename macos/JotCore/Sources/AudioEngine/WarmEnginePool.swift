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

import AVFoundation
import Foundation

/// Keeps one capture graph built and prepared while the app is idle, so a key
/// press pays only `engine.start()`.
///
/// Measured on Bluetooth routes: building the graph costs 75–135 ms, which is
/// where the first words are lost. Preparing does not start audio or light the
/// mic indicator.
@MainActor
public final class WarmEnginePool {
    private var spare: AudioCaptureEngine?
    private var buildingSpare = false
    /// Bumped by `refresh()`. A build from an older generation is dropped on arrival.
    private var generation = 0

    /// The setup meter owns the route until its last tap has stopped.
    public var checkingMicrophone = false {
        didSet {
            if checkingMicrophone != oldValue { refresh() }
        }
    }

    public init() {}

    /// The engine for a session starting now. The next spare is the caller's to
    /// ask for, once this one has let go of the microphone: preparing a second
    /// graph on the same device while the first is starting is work the audio
    /// system does not need in the moment the first words are spoken.
    public func take() -> AudioCaptureEngine {
        if let spare {
            self.spare = nil
            return spare
        }
        return AudioCaptureEngine()
    }

    public func prewarmNext() {
        guard !checkingMicrophone, spare == nil, !buildingSpare else { return }
        // Never touch the mic stack before authorization: it triggers the OS prompt.
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        buildingSpare = true
        let builtFor = generation
        Task.detached(priority: .utility) {
            let engine = AudioCaptureEngine()
            let warmed = engine.prewarm()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.buildingSpare = false
                guard builtFor == self.generation else {
                    Log.audio.info("warm capture graph went stale mid-build — rebuilding")
                    self.prewarmNext()
                    return
                }
                if warmed {
                    self.spare = engine
                }
            }
        }
    }

    /// Drops the spare when the input route changes and builds a fresh one.
    public func refresh() {
        generation += 1
        spare = nil
        prewarmNext()
    }
}
