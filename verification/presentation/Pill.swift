import Foundation

/* outcome type */

enum AVCaptureDevice {
    enum Kind { case audio }
    enum Status { case authorized, denied }
    static func authorizationStatus(for type: Kind) -> Status { .authorized }
}

struct EarconPlayer {
    enum Earcon: String { case success }
    var cues: [Earcon] = []
    mutating func play(_ cue: Earcon) { cues.append(cue) }
}

enum JotMotion {
    enum Dwell {
        static let learnedToast = 3.0
        static let missingWords = 5.0
    }
}

@main
@MainActor
final class Pill {
    enum Missing { case modelStoppedEarly, microphoneDroppedOut }
    enum Silence { case noSpeech, tooNoisy, disputed }
    enum Frame {
        case success(words: Int?), notice(String), learned(term: String, more: Int)
    }
    struct Learned { let headline: String; let entries: [String] }
    private struct ServiceRequest {}
    private var services: Pill { self }
    private func isCurrent(_ request: ServiceRequest) -> Bool { true }
    private var coordinator: Pill { self }
    private var queue: Pill { self }
    private var onWordsMissing: ((Missing) -> Void)?
    private var onDrained: ((Int) -> Void)?
    private var earcons = EarconPlayer()
    private var insertedWordCount: Int? = 2
    private var queuedForSleep = false
    private var lastSilenceReason = Silence.noSpeech
    private var state: Pill { self }
    private var isAtRest = true
    private var consecutiveSilentSessions = 0
    private var pillIsResting = true
    private var correctionHoldUntil = ContinuousClock.now
    private var pendingWarnings: [String] = []
    private var pendingNotice: (message: String, seconds: TimeInterval, sound: EarconPlayer.Earcon?, request: ServiceRequest?)?
    private var pendingLearned: Learned?
    private var shownLearned: Learned?
    private var displayed = [String]()

    private func setPill(_ frame: Frame) {
        pillIsResting = false
        switch frame {
        case .success: displayed.append("success")
        case .learned: displayed.append("learned")
        case .notice(let message): displayed.append(message)
        }
    }

    private func dismissAfter(_ seconds: TimeInterval) { precondition(seconds > 0) }
    private func refreshStatus() {}
    private func dismiss() {
        pillIsResting = true
        drainDeferredPill()
    }
    private func bind() {
        /* bind */
    }
    /* decisions */

    static func main() {
        SystemProbe.check()
        let disputed = Pill()
        disputed.lastSilenceReason = .disputed
        disputed.handleOutcome(.silent)
        precondition(disputed.displayed.first?.contains("retry") == true
                     && disputed.displayed.first?.contains("History") == true && disputed.earcons.cues.isEmpty)
        for (name, outcome) in [("copied", DictationOutcome.copiedToClipboard), ("inserted", .inserted),
                                ("secure", .heldForSecureField), ("queued", .queuedForRetry)] {
            let probe = Pill()
            probe.handleOutcome(outcome)
            print(name, probe.earcons.cues.first?.rawValue ?? "none", probe.displayed[0], separator: "|")
        }
        // The coordinator's warning queues before the terminal frame.
        // The background completion arrives while that frame is visible.
        for lost in [Missing.modelStoppedEarly, .microphoneDroppedOut] {
            for outcome in [DictationOutcome.inserted, .copiedToClipboard, .heldForSecureField] {
                for queued in [false, true] {
                    let p = Pill()
                    p.bind()
                    p.onWordsMissing?(lost)
                    p.handleOutcome(outcome)
                    let initial = p.displayed
                    if queued { p.onDrained?(1) }
                    precondition(p.displayed == initial)
                    p.dismiss()
                    p.dismiss()
                    p.dismiss()
                    print("notice", String(describing: lost), String(describing: outcome),
                          queued ? "drain" : "alone", p.displayed.joined(separator: "~"), separator: "|")
                }
            }
        }
    }
}
