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

import CoreGraphics
import Foundation
import Observation

// Foundation UserDefaults.init(suiteName:), reviewed 2026-12-26.
// Never consult the app's preferences or recordings in this executable.
private let suiteName = "WhisperJot-prefs-" + UUID().uuidString
private func isolatedDefaults() -> UserDefaults {
    guard let defaults = UserDefaults(suiteName: suiteName) else { preconditionFailure("missing isolated defaults") }
    return defaults
}
enum AppIdentity {
    static var storageFolderName: String { preconditionFailure("recordings root missing") }
}
@MainActor enum Sweeps {
    static var pending: [() -> Void] = []
    static func run(_ index: Int = 0) { pending.remove(at: index)() }
}

@main @MainActor
final class Replay {
    let settings = ObservableSettings.shared
    var engine: Replay { self }
    var router = HotkeyRouter()
    var time: TimeInterval = 0
    func setKey(_ key: HotkeyKey) { _ = router.setKey(key, at: time) }
    func setDoubleTapLockEnabled(_ on: Bool) { router.doubleTapLockEnabled = on }

    /* controller */

    func switches() -> Bool {
        let bindings: [(String, ReferenceWritableKeyPath<ObservableSettings, Bool>, KeyPath<SettingsStore, Bool>)] = [
            ("doubleTapLock", \.doubleTapLockEnabled, \.doubleTapLockEnabled),
            ("showIdleIndicator", \.showIdleIndicator, \.showIdleIndicator),
            ("soundsEnabled", \.soundsEnabled, \.soundsEnabled),
            ("smartTranscription", \.smartTranscriptionEnabled, \.smartTranscriptionEnabled),
            ("speechGate", \.speechGate, \.speechGate),
            ("learnFromEdits", \.learnFromEdits, \.learnFromEdits),
            ("useScreenContext", \.useScreenContext, \.useScreenContext),
            ("experimentalNoiseHandling", \.experimentalNoiseHandling, \.experimentalNoiseHandling),
            ("pasteWaitsForRead", \.pasteWaitsForRead, \.pasteWaitsForRead),
            ("submitsAfterInsert", \.submitsAfterInsert, \.submitsAfterInsert),
            ("parakeetVocabularyBoosting", \.parakeetVocabularyBoosting, \.parakeetVocabularyBoosting),
            ("unloadLocalModelWhenIdle", \.unloadLocalModelWhenIdle, \.unloadLocalModelWhenIdle),
        ]
        var wrong = 0
        for n in 0..<(1 << bindings.count) {
            let code = n ^ (n >> 1)
            for (i, pair) in bindings.enumerated() {
                let on = code & (1 << i) != 0
                if n == 0 || settings[keyPath: pair.1] != on { settings[keyPath: pair.1] = on }
            }
            let raw = isolatedDefaults()
            let reopened = SettingsStore()
            for (i, pair) in bindings.enumerated() {
                let on = code & (1 << i) != 0
                if settings[keyPath: pair.1] != on || reopened[keyPath: pair.2] != on
                    || (raw.object(forKey: pair.0) != nil && raw.bool(forKey: pair.0) != on) { wrong += 1 }
            }
        }
        for minutes in -5...250 {
            settings.localModelIdleMinutes = minutes
            if SettingsStore().localModelIdleMinutes != min(240, max(5, minutes)) { wrong += 1 }
        }
        print("\(wrong == 0 ? "PASS" : "FAIL") Mac preferences: 4096 assignments and 256 idle limits, \(wrong) wrong values")
        return wrong == 0
    }

    func edge(_ down: Bool, at stamp: TimeInterval) -> HotkeyProcessor.Effects {
        time = stamp
        let flags: CGEventFlags = switch router.key {
        case .fn: .maskSecondaryFn
        case .rightCommand: .init(rawValue: CGEventFlags.maskCommand.rawValue | 0x10)
        case .rightOption: .init(rawValue: CGEventFlags.maskAlternate.rawValue | 0x40)
        case .rightControl: .init(rawValue: CGEventFlags.maskControl.rawValue | 0x2000)
        }
        return router.flagsChanged(keyCode: router.key.keyCode, flags: down ? flags : [], at: time).effects
    }

    func hotkeys() -> Bool {
        var changed = 0, disabled = 0, controls = 0
        for before in HotkeyKey.allCases {
            for after in HotkeyKey.allCases {
                for enabled in [false, true] {
                    settings.hotkeyKey = before
                    settings.doubleTapLockEnabled = true
                    router = HotkeyRouter()
                    applyHotkeySettings()
                    precondition(edge(true, at: 0).intents == [.begin])
                    precondition(edge(false, at: 0.125).armTimer == 0.5)
                    time = 0.25
                    settings.hotkeyKey = after
                    settings.doubleTapLockEnabled = enabled
                    applyHotkeySettings()
                    precondition(router.key == after && router.doubleTapLockEnabled == enabled)
                    let second = edge(true, at: 0.375)
                    _ = edge(false, at: 0.875)
                    let locked = second.intents.contains(.lockIn) && router.processor.phase == .locked
                    if before == after && enabled { precondition(locked); controls += 1 }
                    else if locked && !enabled { disabled += 1 }
                    else if locked { changed += 1 }
                }
            }
        }
        precondition(controls == 4)
        let valid = changed == 0 && disabled == 0
        print("\(valid ? "PASS" : "FAIL") Mac pending tap: locked after key change=\(changed), after disable=\(disabled)")
        return valid
    }

    func sweeps(_ tmp: URL) throws -> Bool {
        var lost = 0, cases = 0
        for earlier in [-1, 0, 1, 7, 30] {
            for newer in [-1, 0, 1, 7, 30] where earlier != newer {
                for order in 0...2 {
                    FileLayout.overrideRoot = tmp.appendingPathComponent(UUID().uuidString)
                    SettingsStore().setAudioRetentionDays(99)
                    settings.audioRetentionDays = earlier
                    if order == 0 { Sweeps.run() }
                    settings.audioRetentionDays = newer
                    precondition(SettingsStore().audioRetentionDays == newer)
                    let id = UUID()
                    let folder = try FileLayout.makeSessionFolder(id: id)
                    var meta = SessionMeta(id: id, startedAt: Date(), status: .inserted)
                    meta.rawTranscript = "example"
                    precondition(meta.write(to: folder))
                    let audio = FileLayout.audioCAF(in: folder)
                    try Data(repeating: 1, count: 32).write(to: audio)
                    let waitingID = UUID()
                    let waiting = try FileLayout.makeSessionFolder(id: waitingID)
                    precondition(SessionMeta(id: waitingID, startedAt: Date(), status: .recorded).write(to: waiting))
                    let onlyCopy = FileLayout.audioCAF(in: waiting)
                    try Data(repeating: 2, count: 32).write(to: onlyCopy)
                    if order == 2 { Sweeps.run(1) }
                    while !Sweeps.pending.isEmpty { Sweeps.run() }
                    precondition(FileManager.default.fileExists(atPath: onlyCopy.path))
                    precondition(SessionMeta.read(from: folder)?.rawTranscript == "example")
                    if FileManager.default.fileExists(atPath: audio.path) != (newer >= 0) { lost += 1 }
                    cases += 1
                }
            }
        }
        print("\(lost == 0 ? "PASS" : "FAIL") Mac delayed sweep: \(lost)/\(cases) diverged from the policy at creation")
        return lost == 0
    }

    static func main() throws {
        defer { isolatedDefaults().removePersistentDomain(forName: suiteName) }
        let p = Replay()
        let switches = p.switches()
        let taps = p.hotkeys()
        let retained = try p.sweeps(URL(fileURLWithPath: CommandLine.arguments[1]))
        if !switches || !taps || !retained { exit(1) }
    }
}
