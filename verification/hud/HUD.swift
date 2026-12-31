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
enum TinyASRRuntime { static func prewarmIfSelected() {} }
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
    var stored: [DictionaryEntry] = []
    func entries() -> [DictionaryEntry] { stored }
    func undoLearned(id: UUID, evidence: EditLearningCoordinator) -> Bool { removed.insert(id).inserted }
    func setCasing(id: UUID, enforced: Bool) { precondition(!enforced); casing.insert(id) }
    func setMisspelling(id: UUID, misspelling: String?) { precondition(misspelling == nil); spelling.insert(id) }
    func decline(term: String) {}
    /* learning */
}

@MainActor enum Clock {
    static var instant = ContinuousClock.now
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
    static var message: String?
    static func notice(_ text: String) -> String { message = text; return text }
    static var undo: (() -> Void)?
    static var stop: (() -> Void)?
    static var undoLabel = ""
    static func observeUndo(_ action: @escaping () -> Void) -> () -> Void { undo = action; return action }
    static func observeStop(_ action: @escaping () -> Void) -> () -> Void { stop = action; return action }
    static func action(_ label: String) -> String { undoLabel = label; return label }
    static func reset() { parts = []; message = nil; stop = nil; undo = nil; undoLabel = "" }
}

@main @MainActor
final class HUD {
    typealias Learned = EditLearningCoordinator.Learned
    var model = PillModel()
    private var hud: HUD { self }
    private var coordinator: HUD { self }
    private final class Queue {
        var onDrained: ((Int) -> Void)?
        var onDrainBlocked: ((ServiceRequest, TranscriptionError) -> Void)?
        var onServiceReply: ((ServiceRequest, ServiceReply) -> Void)?
        var mayRetryAutomatically: (SettingsStore.Provider) -> Bool = { _ in true }
    }
    private let queue = Queue()
    enum Missing { case modelStoppedEarly, microphoneDroppedOut }
    var onWordsMissing: ((Missing) -> Void)?
    var onDrained: ((Int) -> Void)? { queue.onDrained }
    var onServiceReply: ((ServiceRequest, ServiceReply) -> Void)?
    let services = ServiceMonitor()
    private var warmEngines: HUD { self }
    var previousState = DictationState.idle
    var state = DictationState.idle
    var earcons = EarconPlayer()
    var learning = EditLearningCoordinator()
    var headset = false, waitingForMicrophone = false, idleEnabled = true
    var keyProblem: DictationFailure?
    var pendingLearned: Learned?, shownLearned: Learned?
    var pendingWarnings: [String] = []
    var pendingNotice: (message: String, seconds: TimeInterval, sound: EarconPlayer.Earcon?, request: ServiceRequest?)?
    var insertedWordCount: Int? = 2
    var consecutiveSilentSessions = 0
    var queuedForSleep = false
    var lastSilenceReason = SilenceReason.noSpeech
    var sessionStartedAt: ContinuousClock.Instant?
    var correctionHoldUntil = Clock.instant
    var elapsedTask: Alarm?, dismissTask: Alarm?, slowTask: Alarm?, correctionDeferral: Alarm?
    struct Backoff {}
    var shortcutBackoff = Backoff()
    var engineActive = true
    var engine: HUD { self }
    func stop() { engineActive = false }
    var panelVisible = false
    func setVisible(_ visible: Bool) { panelVisible = visible }
    func repositionToActiveScreen() {}
    var lastGap: SetupGap?
    var lastMenuBarStatus: MenuBarStatus?
    var onMenuBarStatus: ((MenuBarStatus) -> Void)?
    func currentSetupGap() -> SetupGap? { lastGap }
    func watchPermissionsIfNeeded() {}
    func resumeSetupAtRest() {}
    func prewarmNext() {}
    func startHandsFree() { handle(.hotkeyBegin); handle(.engineStarted); handle(.lockIn) }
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
                    Clock.instant += .seconds(elapsed)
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
                Clock.instant += .seconds(hint == hints[1] ? 540 : 12)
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
        let origin = Clock.instant
        for half in 0...1200 {
            Clock.instant = origin + .milliseconds(500 * half)
            p.elapsedTask?.fire()
            let seconds = half / 2
            let expected = "\(seconds / 60):" + (seconds % 60 < 10 ? "0" : "") + "\(seconds % 60)"
            precondition(PillView(model: p.model).probeTime == expected)
        }
        var jumps = 0
        for jump in [-120, -60, -1, 0, 1, 60, 120] {
            let probe = recording(locked: true)
            Clock.instant += .seconds(30)
            Clock.now.addTimeInterval(Double(30 + jump))
            probe.elapsedTask?.fire()
            if probe.draw().probeTime != "0:30" { jumps += 1 }
        }
        check("elapsed duration after a wall-clock adjustment", jumps, of: 7)

        var wrongCue = 0
        for jump in [-120, 0, 120] {
            for ms in [499, 500, 501] {
                let probe = recording(locked: false)
                Clock.instant += .milliseconds(ms)
                Clock.now.addTimeInterval(Double(jump) + Double(ms) / 1000)
                probe.handle(.cancel)
                if probe.earcons.cues.contains(.cancel) != (ms > 500) { wrongCue += 1 }
            }
        }
        check("cancel cue at the half-second boundary", wrongCue, of: 9)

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
                Clock.instant += .seconds(3)
                probe.slowTask?.fire()
                precondition(probe.slowTask?.interval == .seconds(3) && probe.model.slow)
                _ = probe.draw()
                if !Observed.parts.contains("slow") { missing += 1 }
            }
        }
        check("three-second status", missing, of: 6)
    }

    static func undo() {
        var bad = 0, cases = 0
        // The extra two-offer run uses the same ID twice. Creation wins
        // over later field edits, otherwise both edits apply to that ID.
        for (count, repeatFirst) in [(1, false), (2, false), (3, false), (2, true)] {
            for code in 0..<(1 << (count * 2)) {
                cases += 1
                let p = recording(locked: true)
                let entries = (0..<count).map { DictionaryEntry(term: "Example\($0)") }
                var remove = Set<UUID>(), casing = Set<UUID>(), spelling = Set<UUID>()
                for i in 0..<count {
                    let entry = entries[repeatFirst ? 0 : i]
                    let action = (code >> (2 * i)) & 3
                    let turnsOnCasing = action & 1 != 0
                    let addsSpelling = action & 2 != 0
                    if action == 0 { remove.insert(entry.id) }
                    if turnsOnCasing { casing.insert(entry.id) }
                    if addsSpelling { spelling.insert(entry.id) }
                    p.showLearned(Learned(entries: [entry],
                                          casingTurnedOn: turnsOnCasing ? [entry.id] : [],
                                          misspellingAdded: addsSpelling ? [entry.id] : []))
                    precondition(p.model.state == .listening(locked: true))
                }
                p.handle(.cancel)
                let unique = repeatFirst ? [entries[0]] : entries
                p.learning.stored = unique
                precondition(p.shownLearned?.entries == unique)
                let v = p.draw()
                precondition(v.interactive && !Observed.undoLabel.isEmpty && Observed.undo != nil)
                let claim = Observed.undoLabel, announcement = v.probeLabel
                Observed.undo?()
                precondition(p.learning.removed == remove && p.learning.casing == casing.subtracting(remove)
                             && p.learning.spelling == spelling.subtracting(remove))
                let affected = p.learning.removed.union(p.learning.casing).union(p.learning.spelling)
                let expected = affected.count == 1
                    ? "Undo dictionary changes for Example0"
                    : "Undo changes to \(affected.count) dictionary entries"
                let headline = unique.count == 1
                    ? "Learned Example0" : "Learned Example0 and \(unique.count - 1) more"
                if claim != expected || announcement != headline { bad += 1 }
            }
        }
        check("Undo action matches its accessibility label", bad, of: cases)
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
                            p.holdCorrection(1.5)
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
                    Clock.instant += .seconds(4)
                    Clock.now.addTimeInterval(4)
                    old?.fire()
                    if p.model.state != before || p.model.slow || p.model.elapsed != .zero || p.earcons.cues != cues {
                        lost += 1
                    }
                    cases += 1
                }
            }
        }
        check("cancelled timers across a new recording", lost, of: cases)
    }

    // Warming and held can look alike, as can all three processing stages.
    // Dismissal returns the display to rest while the core stays terminal.
    private var session: String {
        let headsetSuffix = waitingForMicrophone ? "+headset" : ""
        switch state {
        case .idle, .cancelled: return "rest"
        case .warming: return "warming" + headsetSuffix
        case .recording(let locked): return (locked ? "locked" : "held") + headsetSuffix
        case .finalizing: return "finalizing"
        case .transcribing: return "transcribing"
        case .inserting: return "inserting"
        case .done(.inserted): return pillIsResting ? "rest" : "success"
        case .failed: return pillIsResting ? "rest" : "error"
        case .done: return "unexpected outcome"
        }
    }

    private func matches(_ phase: Substring, _ expected: Substring, _ preview: Substring) -> Bool {
        let view = draw()
        let output: String
        switch model.state {
        case .idleDot: output = "rest"
        case .listening(let locked): output = locked ? "locked" : "held"
        case .processing:
            output = Observed.parts.contains("slow") ? "slow" : "processing"
            guard view.probeLabel == (expected == "slow" ? "Still working…" : "Processing"),
                  slowTask != nil, slowTask?.cancelled == false else { return false }
        case .notice(_, let locked): output = locked ? "lockedNotice" : "notice"
        case .success: output = "success"
        case .error: output = "error"
        default: return false
        }
        let needsStop = expected == "locked" || expected == "lockedNotice"
        return session == phase && output == expected && model.slow == (expected == "slow")
            && (Observed.stop != nil) == needsStop && (!needsStop || view.interactive)
            && Observed.parts.contains("live") == (preview == "live")
            && Observed.parts.contains("correction") == (preview == "correction")
    }

    static func edges() {
        var count = 0, lost = 0
        while let row = readLine() {
            let pair = row.split(separator: " ")
            precondition(pair.count == 7)
            let p = HUD()
            p.bind()
            p.transition(to: .idle)
            var matches = true
            for (index, event) in pair[0].enumerated() {
                if index == pair[0].count - 1 { matches = p.matches(pair[1], pair[2], pair[3]) }
                let timer = p.slowTask
                switch event {
                case "A", "B": p.headset = event == "B"; p.handle(.hotkeyBegin)
                case "R": p.handle(.engineStarted)
                case "H": p.microphoneIsHearing()
                case "L": p.handle(.lockIn)
                case "N": p.coach("Mic changed — kept recording")
                case "D": p.dismissTask?.fire()
                case "S": Clock.instant += .seconds(3); timer?.fire()
                case "C": p.handle(.cancel)
                case "F": p.handle(.finalize)
                case "T": p.handle(.audioFinalized)
                case "I": p.handle(.transcriptReady)
                case "U": p.handle(.inserted)
                case "Z": p.handle(p.state == .finalizing ? .noAudioCaptured : .transcriptFailed(.network))
                case "V", "K":
                    p.clearCorrection()
                    p.model.partial = "a temporary guess"
                    if event == "K" {
                        p.model.correction = TranscriptDiff.Correction(verbatim: p.model.partial, cleaned: "A guess.")
                        p.model.partial = "A guess."
                    }
                case "E": p.clearCorrection()
                case "X":
                    _ = p.draw()
                    precondition(Observed.stop != nil)
                    Observed.stop?()
                default: preconditionFailure("unscripted event")
                }
                if let timer {
                    if p.state.isTerminal {
                        precondition(timer.cancelled && p.slowTask == nil, row)
                        timer.fire() // a late wake must not resurrect the status
                    } else {
                        precondition(timer === p.slowTask, row)
                    }
                }
            }
            if !matches || !p.matches(pair[4], pair[5], pair[6]) {
                if lost == 0 { print("First control mismatch: \(row)") }
                lost += 1
            }
            count += 1
        }
        precondition(count > 0)
        check("state and controls on model edges", lost, of: count)
    }

    static func feedbackWithoutShortcut() {
        var missed = 0, count = 0
        for enabled in [false, true] {
            let p = HUD()
            p.engineActive = false
            p.idleEnabled = enabled
            p.bind()
            func expect(_ frame: PillState) {
                if p.model.state != frame || p.panelVisible != (frame != .hidden) { missed += 1 }
                count += 1
            }
            expect(.hidden)
            p.transition(to: .idle)
            expect(.hidden)
            if let notice = retryNotice(for: .saveFailed, provider: .gemini) {
                p.showNotice(notice.message, for: notice.seconds, sound: notice.sound)
                expect(.notice(notice.message))
                p.dismissTask?.fire()
                expect(.hidden)
            } else { missed += 1 }
            p.showError("Failed")
            expect(.error("Failed"))
            p.dismissTask?.fire()
            expect(.hidden)
            p.send("L")
            expect(.learned(term: "Example", more: 0))
            _ = p.draw()
            if Observed.undo == nil { missed += 1 }
            p.dismissTask?.fire()
            expect(.hidden)
            p.showBackgroundNotice("Recovered", for: 3, sound: nil)
            expect(.notice("Recovered"))
            p.transition(to: .idle)
            expect(.notice("Recovered"))
            p.engineActive = true
            p.refreshStatus()
            expect(.notice("Recovered"))
            p.lastGap = .microphone
            p.refreshStatus()
            expect(.notice("Recovered"))
            p.idleEnabled.toggle()
            p.refreshRestingPill()
            expect(.notice("Recovered"))
            p.dismissTask?.fire()
            expect(.hidden)
            p.engineActive = true
            p.lastGap = nil
            p.idleEnabled = enabled
            p.refreshStatus()
            expect(enabled ? .idleDot : .hidden)
            p.startHandsFree()
            p.showNotice("Device changed", for: 3, sound: nil)
            expect(.notice("Device changed", locked: true))
            _ = p.draw()
            if Observed.stop == nil { missed += 1 }
            Observed.stop?()
            expect(.processing)
        }
        check("feedback without shortcut, later Stop", missed, of: count)
    }

    static func main() {
        if CommandLine.arguments.contains("--notices") {
            notices()
            if failures > 0 { exit(1) }
            return
        }
        feedbackWithoutShortcut()
        receipts()
        edges()
        Placement.check()
        controls()
        clockAndSlow()
        correctionDeadlines()
        deliveryDuringCorrection()
        processingSweep()
        undo()
        oldCallbacks()
        print("Mac HUD: 1201 half-second positions and 32 listening layouts")
        if failures > 0 { exit(1) }
    }
}

extension HUD {
    private func send(_ action: Character) {
        switch action {
        case "B":
            let stale = [dismissTask, correctionDeferral]
            startHandsFree()
            for alarm in stale { alarm?.fire() }
        case "F":
            handle(.finalize)
            handle(.audioFinalized)
            handle(.transcriptReady)
        case "P", "M", "G", "p", "m", "g":
            if action.isLowercase { holdCorrection(1) }
            // The coordinator has finished but its queued UI transition has
            // not yet run when the missing-words callback is delivered.
            guard let next = DictationStateMachine.transition(state, on: .inserted) else {
                preconditionFailure("result outside insertion")
            }
            state = next
            if action.uppercased() == "M" { onWordsMissing?(.modelStoppedEarly) }
            if action.uppercased() == "G" { onWordsMissing?(.microphoneDroppedOut) }
            transition(to: state)
        case "H": Clock.instant += .seconds(1); correctionDeferral?.fire()
        case "C": handle(.cancel)
        case "L": showLearned(Learned(entries: [DictionaryEntry(term: "Example")]))
        case "N": onDrained?(1)
        case "D": dismissTask?.fire()
        default: preconditionFailure("unknown notice event")
        }
    }

    // Apple SwiftUI ImageRenderer.cgImage and accessibilityLabel(_:)
    // checked 2026-12-27. Compare the constructed Text and the supplied
    // accessibility description independently of the pending slots.
    private func displayed() -> String {
        let view = draw()
        switch model.state {
        case .idleDot where idleEnabled, .hidden where !idleEnabled: return "idle"
        case .listening(true) where Observed.stop != nil && view.interactive: return "locked"
        case .processing: return state.isTerminal ? "hold" : "inserting"
        case .success: return "result"
        case .learned where Observed.undo != nil && view.interactive: return "learned"
        case .notice(let message, false):
            guard Observed.message == message, view.probeLabel == message else { return "label mismatch" }
            return Self.kind(message)
        default: return "wrong controls"
        }
    }

    private static func kind(_ message: String) -> String {
        switch message {
        case "Some words may be missing — the recording is in History": return "M"
        case "The mic dropped out for a moment — check the text": return "G"
        case "Your queued dictation is ready — it's in History": return "background"
        default: return "unknown notice"
        }
    }

    private func snapshot(_ visible: String) -> String {
        var fields = [visible] + pendingWarnings.map { Self.kind($0) }
        if pendingLearned != nil { fields.append("learned") }
        if let notice = pendingNotice { fields.append(Self.kind(notice.message)) }
        return fields.joined(separator: ",")
    }

    // Apple ImageRenderer.cgImage and NSBitmapImageRep.colorAt(x:y:),
    // checked 2026-12-30. The center stays inside the middle bar at every phase.
    static func processingSweep() {
        for reduced in [false, true] {
            let samples = (0...16).compactMap { step -> NSColor? in
                let meter = WaveformView(
                    model: PillModel(), processing: true, reduceMotion: reduced,
                    sampleTime: JotMotion.Waveform.sweep * Double(step) / 16
                )
                guard let image = ImageRenderer(content: meter).cgImage else { return nil }
                let bitmap = NSBitmapImageRep(cgImage: image)
                return bitmap.colorAt(x: image.width / 2, y: image.height / 2)
            }
            let colors = Set(samples).count
            let valid = samples.count == 17 && samples.first == samples.last
                && (reduced ? colors == 1 : colors > 4)
            check(reduced ? "static processing dots" : "continuous processing gradient", valid ? 0 : 1, of: 1)
        }
    }

    static func deliveryDuringCorrection() {
        let outcomes: [(DictationEvent, String)] = [
            (.insertionFellBackToClipboard, "Copied — press ⌘V to paste"),
            (.frontmostChangedAwaitingChip, "Delivery interrupted — copy the full text from History"),
            (.insertionBlockedSecure, "Secure input is on — saved to History"),
        ]
        var lost = 0
        for (event, expected) in outcomes {
            for hold in [JotMotion.Correction.sweep, JotMotion.Correction.editHold] {
                let p = recording(locked: false)
                p.send("F")
                p.preview("Can you send it?")
                p.holdCorrection(hold)
                p.handle(event)
                let notice = p.draw()
                if notice.probeLabel != expected || Observed.message != expected || p.correctionDeferral != nil
                    || !p.model.partial.isEmpty || p.correctionHoldUntil > Clock.instant { lost += 1 }
                let dismiss = p.dismissTask
                p.handle(.hotkeyBegin)
                Clock.instant += .seconds(hold)
                dismiss?.fire()
                precondition(p.model.state == .listening(locked: false))
            }
        }
        check("immediate delivery instructions during a correction", lost, of: outcomes.count * 2)
    }

    static func correctionDeadlines() {
        var cases = 0, wrongDelay = 0, lost = 0, wrongPreview = 0
        for reason: Character in ["M", "G"] {
            for elapsed in [0, 500, 1500, 2000] {
                for before in [-120, 0, 120] {
                    for after in [-120, 0, 120] {
                        let p = recording(locked: true)
                        p.send("F")
                        p.preview("temporary words")
                        p.holdCorrection(1.5)
                        Clock.instant += .milliseconds(elapsed)
                        Clock.now.addTimeInterval(Double(elapsed) / 1000 + Double(before))
                        let remaining = max(0, 1500 - elapsed)
                        p.preview("")
                        if p.model.partial.isEmpty != (remaining == 0) { wrongPreview += 1 }
                        p.send(reason)
                        let deferred = p.correctionDeferral
                        let frame = p.displayed()
                        Clock.instant += .milliseconds(remaining)
                        Clock.now.addTimeInterval(Double(remaining) / 1000 + Double(after))
                        deferred?.fire()
                        if frame != (remaining > 0 ? "hold" : "result")
                            || (deferred?.interval ?? .zero) != .milliseconds(remaining) {
                            wrongDelay += 1
                        }
                        Clock.instant += .milliseconds(700)
                        Clock.now.addTimeInterval(0.7)
                        p.send("D")
                        if p.displayed() != String(reason) || !p.pendingWarnings.isEmpty { lost += 1 }
                        cases += 1
                    }
                }
            }
        }
        check("preview clear across clock changes", wrongPreview, of: cases)
        check("correction delay across clock changes", wrongDelay, of: cases)
        check("warning delivered after correction and dismissal", lost, of: cases)
    }

    static func notices() {
        var count = 0, failed = 0
        while let row = readLine() {
            let parts = row.split(separator: " ")
            precondition(parts.count == 5)
            guard let edge = parts[0].last else { preconditionFailure("empty trace") }
            for enabled in [false, true] {
                let p = HUD()
                p.idleEnabled = enabled
                p.bind()
                p.transition(to: .idle)
                for event in parts[0].dropLast() { p.send(event) }
                let before = p.snapshot(p.displayed())
                p.send(edge)
                let visible = p.displayed()
                let after = p.snapshot(visible)
                var seen = [visible]
                for event in parts[3] where event != "-" {
                    p.send(event)
                    seen.append(p.displayed())
                }
                if before != parts[1] || after != parts[2] || seen.joined(separator: ",") != parts[4] {
                    if failed == 0 { print("First notice mismatch: \(row), got \(before) → \(after), \(seen)") }
                    failed += 1
                }
                count += 1
            }
        }
        precondition(count > 0)
        check("warning order and accessibility", failed, of: count)
    }
}
