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

import SwiftUI

enum AppIdentity { static let displayName = "Test" }
enum AVCaptureDevice {
    enum Kind { case audio }
    enum Status { case authorized }
    static func authorizationStatus(for type: Kind) -> Status { .authorized }
}
enum ParakeetModel { static func prewarmIfSelected() {} }
enum TranscribeNative { static func prewarmIfSelected() {} }
struct EarconPlayer {
    enum Earcon { case start, stop, lock, error, cancel, success }
    var cues: [Earcon] = []
    mutating func play(_ cue: Earcon) { cues.append(cue) }
}

struct DictionaryEntry: Sendable, Equatable {
    let id = UUID()
    let term: String
}

@MainActor
final class EditLearningCoordinator {
    var removed = Set<UUID>()
    var casing = Set<UUID>()
    var spelling = Set<UUID>()
    private var dictionary: EditLearningCoordinator { self }
    private var evidence: EditLearningCoordinator { self }
    func dictationWillBegin() {}
    func didInsert(_ text: String, targetPID: pid_t?, bundleID: String?) {}
    func undoLearned(id: UUID, evidence: EditLearningCoordinator) { removed.insert(id) }
    func setCasing(id: UUID, enforced: Bool) { precondition(!enforced); casing.insert(id) }
    func setMisspelling(id: UUID, misspelling: String?) { precondition(misspelling == nil); spelling.insert(id) }
    func decline(term: String) {}
    /* learning */
}

@MainActor enum Clock {
    static var now = Date(timeIntervalSinceReferenceDate: 1_000_000)
}

@MainActor final class Alarm {
    var interval = Duration.zero
    var cancelled = false
    let body: (Alarm) -> Void
    init(_ body: @escaping (Alarm) -> Void) { self.body = body }
    func cancel() { cancelled = true }
    func fire() { body(self) }
}

@MainActor enum Observed {
    static var parts = Set<String>()
    static var undo: (() -> Void)?
    static var stop: (() -> Void)?
    static var undoLabel = ""
    static func observeUndo(_ action: @escaping () -> Void) -> () -> Void { undo = action; return action }
    static func observeStop(_ action: @escaping () -> Void) -> () -> Void { stop = action; return action }
    static func action(_ label: String) -> String { undoLabel = label; return label }
    static func reset() { parts = []; stop = nil; undo = nil; undoLabel = "" }
}

@main @MainActor
final class HUD {
    typealias Learned = EditLearningCoordinator.Learned
    var model = PillModel()
    private var hud: HUD { self }
    private var coordinator: HUD { self }
    private var warmEngines: HUD { self }
    var previousState = DictationState.idle
    var state = DictationState.idle
    var earcons = EarconPlayer()
    var learning = EditLearningCoordinator()
    var headset = false, waitingForMicrophone = false, idleEnabled = true
    var keyProblem: DictationFailure?
    var pendingLearned: Learned?, shownLearned: Learned?
    var pendingNotice: (message: String, seconds: TimeInterval, sound: EarconPlayer.Earcon?)?
    var lastResult: String? = "two words"
    var consecutiveSilentSessions = 0
    var queuedForSleep = false
    var lastSilenceReason = SilenceReason.noSpeech
    var sessionStartedAt: Date?
    var correctionHoldUntil = Date.distantPast
    var elapsedTask: Alarm?, dismissTask: Alarm?, slowTask: Alarm?, correctionClear: Alarm?, correctionDeferral: Alarm?
    func repositionToActiveScreen() {}
    func refreshStatus(for state: DictationState = .idle) {}
    func prewarmNext() {}
    func startHandsFree() { handle(.hotkeyBegin); handle(.engineStarted); handle(.lockIn) }
    static func copy(for failure: DictationFailure) -> String { String(describing: failure) }
    func handle(_ event: DictationEvent) {
        guard let next = DictationStateMachine.transition(state, on: event) else { preconditionFailure("invalid \(event)") }
        state = next
        transition(to: next)
    }

    /* methods */

    // Apple SwiftUI ImageRenderer.cgImage and accessibilityElement(children:),
    // reviewed 2026-12-26. Render offscreen without creating the app's panel.
    func draw() -> PillView {
        Observed.reset()
        let view = PillView(model: model)
        let renderer = ImageRenderer(content: view)
        let image = renderer.cgImage
        precondition(image != nil || model.state == .hidden)
        return view
    }

    static var failures = 0

    static func check(_ property: String, _ lost: Int, of total: Int) {
        if lost > 0 { failures += 1 }
        print("\(lost > 0 ? "FAIL" : "PASS") Mac HUD \(property): \(lost) of \(total) mismatches")
    }

    static func recording(locked: Bool, headset: Bool = false) -> HUD {
        let p = HUD()
        p.headset = headset
        p.bind()
        p.handle(.hotkeyBegin)
        p.handle(.engineStarted)
        if locked { p.handle(.lockIn) }
        return p
    }

    static func controls() {
        let hints = ["Mic changed — kept recording", "One minute left — 10-minute limit"]
        let opening = recording(locked: true, headset: true)
        let waiting = opening.draw()
        precondition(waiting.probeLabel == "Starting your headset's mic…")
        check("Stop before first headset buffer", Observed.stop == nil || !waiting.interactive ? 1 : 0, of: 1)
        var hidden = 0
        for live in [false, true] {
            for locked in [false, true] {
                for elapsed in [0.0, 9.5, 10.0, 59.5, 60.0, 539.5, 540.0, 599.5] {
                    let p = recording(locked: locked, headset: true)
                    p.microphoneIsHearing()
                    if live { p.model.partial = "a temporary guess" }
                    Clock.now.addTimeInterval(elapsed)
                    p.elapsedTask?.fire()
                    let view = p.draw()
                    precondition(view.interactive == locked && (Observed.stop != nil) == locked)
                    precondition(view.probeLabel == (locked ? "Listening — hands-free locked" : "Listening"))
                    precondition(Observed.parts.contains("locked timer") == locked)
                    precondition(Observed.parts.contains("held timer") == (!locked && elapsed >= 10))
                    precondition(p.elapsedTask?.interval == .milliseconds(500))
                    if locked {
                        Observed.stop?()
                        precondition(p.state == .finalizing && p.model.state == .processing)
                    }
                }
            }
            for hint in hints {
                let p = recording(locked: true)
                if live { p.model.partial = "a temporary guess" }
                Clock.now.addTimeInterval(hint == hints[1] ? 540 : 12)
                p.elapsedTask?.fire()
                p.coach(hint)
                let v = p.draw()
                if Observed.stop == nil || !v.interactive { hidden += 1 }
                let dismiss = p.dismissTask
                Clock.now.addTimeInterval(3)
                dismiss?.fire()
                precondition(dismiss?.interval == .seconds(3))
                precondition(p.draw().interactive && Observed.stop != nil)
                Observed.stop?()
                precondition(p.state == .finalizing)
            }
        }
        check("Stop during coaching", hidden, of: 4)
    }

    static func clockAndSlow() {
        let p = recording(locked: true)
        let origin = Clock.now
        for half in 0...1200 {
            Clock.now = origin.addingTimeInterval(Double(half) / 2)
            p.elapsedTask?.fire()
            let seconds = half / 2
            let expected = "\(seconds / 60):" + (seconds % 60 < 10 ? "0" : "") + "\(seconds % 60)"
            precondition(PillView(model: p.model).probeTime == expected)
        }
        var jumps = 0
        for jump in [-120, -60, -1, 0, 1, 60, 120] {
            let probe = recording(locked: true)
            Clock.now.addTimeInterval(Double(30 + jump))
            probe.elapsedTask?.fire()
            if probe.draw().probeTime != "0:30" { jumps += 1 }
        }
        check("elapsed duration after a wall-clock adjustment", jumps, of: 7)

        var missing = 0
        for stage in 0...2 {
            for live in [false, true] {
                let probe = recording(locked: false)
                if live { probe.model.partial = "a temporary guess" }
                probe.handle(.finalize)
                if stage >= 1 { probe.handle(.audioFinalized) }
                if stage == 2 { probe.handle(.transcriptReady) }
                _ = probe.draw()
                precondition(!Observed.parts.contains("slow"))
                Clock.now.addTimeInterval(3)
                probe.slowTask?.fire()
                precondition(probe.slowTask?.interval == .seconds(3) && probe.model.slow)
                _ = probe.draw()
                if !Observed.parts.contains("slow") { missing += 1 }
            }
        }
        check("three-second status", missing, of: 6)
    }

    static func undo() {
        var bad = 0
        for count in 1...3 {
            for code in 0..<(1 << (count * 2)) {
                let p = recording(locked: true)
                let entries = (0..<count).map { DictionaryEntry(term: "Example\($0)") }
                var learned = Learned(entries: entries)
                var remove = Set<UUID>()
                for (i, entry) in entries.enumerated() {
                    let action = (code >> (2 * i)) & 3
                    if action == 0 { remove.insert(entry.id) }
                    if action & 1 != 0 { learned.casingTurnedOn.insert(entry.id) }
                    if action & 2 != 0 { learned.misspellingAdded.insert(entry.id) }
                }
                for entry in entries {
                    let ids: Set<UUID> = [entry.id]
                    p.showLearned(Learned(entries: [entry],
                                          casingTurnedOn: learned.casingTurnedOn.intersection(ids),
                                          misspellingAdded: learned.misspellingAdded.intersection(ids)))
                    precondition(p.model.state == .listening(locked: true))
                }
                p.handle(.cancel)
                precondition(p.shownLearned == learned)
                let v = p.draw()
                precondition(v.interactive && !Observed.undoLabel.isEmpty && Observed.undo != nil)
                let claim = Observed.undoLabel
                Observed.undo?()
                precondition(p.learning.removed == remove && p.learning.casing == learned.casingTurnedOn
                             && p.learning.spelling == learned.misspellingAdded)
                // A label promising only the removal of one word must describe
                // exactly that effect, even when the visible toast merged edits.
                if claim == "Undo — remove Example0 from your dictionary"
                    && (remove != [entries[0].id] || count != 1) { bad += 1 }
            }
        }
        check("Undo action matches its accessibility label", bad, of: 84)
    }

    static func oldCallbacks() {
        var cases = 0, lost = 0
        for kind in 0..<4 {
            for enabled in [false, true] {
                for stage in 0...5 {
                    let p = recording(locked: true)
                    p.idleEnabled = enabled
                    var old = p.elapsedTask
                    if kind == 1 { p.coach("Mic changed"); old = p.dismissTask }
                    if kind >= 2 {
                        p.handle(.finalize)
                        old = p.slowTask
                        if kind == 3 {
                            p.handle(.audioFinalized)
                            p.handle(.transcriptReady)
                            p.correctionHoldUntil = Clock.now.addingTimeInterval(1.5)
                            p.handle(.inserted)
                            old = p.correctionDeferral
                        }
                    }
                    if kind != 3 { p.handle(.cancel) }
                    precondition(old != nil)
                    p.handle(.hotkeyBegin)
                    for event in [DictationEvent.engineStarted, .lockIn, .finalize, .audioFinalized, .transcriptReady].prefix(stage) {
                        p.handle(event)
                    }
                    let before = p.model.state
                    let cues = p.earcons.cues
                    Clock.now.addTimeInterval(4)
                    old?.fire()
                    if p.model.state != before || p.model.slow || p.model.elapsed != 0 || p.earcons.cues != cues {
                        lost += 1
                    }
                    cases += 1
                }
            }
        }
        check("cancelled timers across a new recording", lost, of: cases)
    }

    static func edges() {
        var count = 0
        while let row = readLine() {
            let pair = row.split(separator: " ")
            precondition(pair.count == 2)
            let p = HUD()
            p.bind()
            for event in pair[0] {
                switch event {
                case "A", "B": p.headset = event == "B"; p.handle(.hotkeyBegin)
                case "R": p.handle(.engineStarted)
                case "H": p.microphoneIsHearing()
                case "L": p.handle(.lockIn)
                case "N": p.coach("Mic changed — kept recording")
                case "D": p.dismissTask?.fire()
                case "S": p.slowTask?.fire()
                case "C": p.handle(.cancel)
                case "F": p.handle(.finalize)
                case "T": p.handle(.audioFinalized)
                case "I": p.handle(.transcriptReady)
                case "U": p.handle(.inserted)
                case "X":
                    _ = p.draw()
                    precondition(Observed.stop != nil)
                    Observed.stop?()
                default: preconditionFailure("unscripted event")
                }
            }
            _ = p.draw()
            let output: String
            switch p.model.state {
            case .idleDot: output = "rest"
            case .listening(let locked): output = locked ? "locked" : "held"
            case .processing: output = Observed.parts.contains("slow") ? "slow" : "processing"
            case .notice(_, let locked): output = locked ? "lockedNotice" : "notice"
            case .success: output = "success"
            default: preconditionFailure(row)
            }
            precondition(output == pair[1] && (Observed.stop != nil) == (output == "locked" || output == "lockedNotice"), row)
            count += 1
        }
        precondition(count > 0)
        print("PASS Mac HUD state and controls on \(count) model edges")
    }

    static func main() {
        edges()
        Placement.check()
        controls()
        clockAndSlow()
        undo()
        oldCallbacks()
        print("Mac HUD: 1201 half-second positions and 32 listening layouts")
        if failures > 0 { exit(1) }
    }
}
