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

import XCTest
@testable import JotCore

/// The session state machine and the hotkey grammar, as shared vectors.
final class SharedVectorSessionTests: XCTestCase {

    // MARK: - State machine: the complete transition table

    struct StateMachineVector: Codable, Equatable {
        struct Transition: Codable, Equatable {
            var from: String
            var on: String
            var to: String
        }
        var states: [String]
        var events: [String]
        /// Every legal transition. Any (state, event) pair not listed is ignored (nil).
        var transitions: [Transition]
    }

    static let failures: [(DictationFailure, String)] = [
        (.audio, "audio"), (.noMicrophone, "noMicrophone"), (.noAudio, "noAudio"),
        (.network, "network"), (.auth, "auth"), (.modelAccess, "modelAccess"),
        (.badRequest, "badRequest"), (.rateLimited, "rateLimited"),
        (.quotaExhausted, "quotaExhausted"), (.timeout, "timeout"), (.localModel, "localModel"),
        (.validation, "validation"), (.safetyBlocked, "safetyBlocked"), (.storage, "storage"),
    ]

    static let outcomes: [(DictationOutcome, String)] = [
        (.inserted, "inserted"), (.awaitingChip, "awaitingChip"),
        (.copiedToClipboard, "copiedToClipboard"), (.heldForSecureField, "heldForSecureField"),
        (.queuedForRetry, "queuedForRetry"), (.silent, "silent"),
    ]

    static let states: [(DictationState, String)] = {
        var all: [(DictationState, String)] = [
            (.idle, "idle"), (.warming, "warming"),
            (.recording(locked: false), "recording"), (.recording(locked: true), "recording:locked"),
            (.finalizing, "finalizing"), (.transcribing, "transcribing"), (.inserting, "inserting"),
            (.cancelled, "cancelled"),
        ]
        all += outcomes.map { (.done($0.0), "done:\($0.1)") }
        all += failures.map { (.failed($0.0), "failed:\($0.1)") }
        return all
    }()

    static let events: [(DictationEvent, String)] = {
        var all: [(DictationEvent, String)] = [
            (.hotkeyBegin, "hotkeyBegin"), (.lockIn, "lockIn"), (.finalize, "finalize"),
            (.cancel, "cancel"), (.abortAccidental, "abortAccidental"),
            (.engineStarted, "engineStarted"), (.audioFinalized, "audioFinalized"),
            (.noAudioCaptured, "noAudioCaptured"), (.silenceOnly, "silenceOnly"),
            (.transcriptReady, "transcriptReady"), (.queuedForRetry, "queuedForRetry"),
            (.inserted, "inserted"), (.insertionFellBackToClipboard, "insertionFellBackToClipboard"),
            (.frontmostChangedAwaitingChip, "frontmostChangedAwaitingChip"),
            (.insertionBlockedSecure, "insertionBlockedSecure"),
        ]
        all += failures.map { (.engineFailed($0.0), "engineFailed:\($0.1)") }
        all += failures.map { (.transcriptFailed($0.0), "transcriptFailed:\($0.1)") }
        return all
    }()

    static func name(of state: DictationState) -> String {
        guard let match = states.first(where: { $0.0 == state }) else {
            preconditionFailure("state \(state) missing from the vector's state list")
        }
        return match.1
    }

    func testStateMachineVectorMatchesSwift() throws {
        var transitions: [StateMachineVector.Transition] = []
        for (state, stateName) in Self.states {
            for (event, eventName) in Self.events {
                guard let next = DictationStateMachine.transition(state, on: event) else { continue }
                transitions.append(.init(from: stateName, on: eventName, to: Self.name(of: next)))
            }
        }
        let vector = StateMachineVector(
            states: Self.states.map(\.1), events: Self.events.map(\.1), transitions: transitions
        )
        try SharedVectors.check("state-machine.json", generated: vector)
    }

    // MARK: - Hotkey grammar: scripted scenarios

    struct HotkeyVector: Codable, Equatable {
        struct Scenario: Codable, Equatable {
            var name: String
            var doubleTapLockEnabled: Bool
            var spaceLockMinimumHold: Double
            var steps: [Step]
        }
        struct Step: Codable, Equatable {
            /// An event fed at `at` seconds, or nil when the step is a notice.
            var event: String?
            var at: Double?
            /// `processor.sessionEnded(press:)`, naming that many-th press.
            var sessionEndedPress: Int?
            /// `processor.reset(press:)`, naming that many-th press.
            var resetPress: Int?
            var expect: Expectation
        }
        struct Expectation: Codable, Equatable {
            var intent: String?
            var armTimer: Double?
            var disarmTimer: Bool
            var isSessionActive: Bool
            var isKeyHeld: Bool
            /// The press the step's effects belong to (none for a reset).
            var press: Int
        }
        var scenarios: [Scenario]
    }

    private enum Input {
        case event(HotkeyProcessor.Event, Double)
        case sessionEnded(press: Int)
        case reset(press: Int)
    }

    private struct ScenarioInput {
        var name: String
        var doubleTap = false
        var spaceHold: Double = 0
        var steps: [Input]
    }

    private static let modifierDelay = HotkeyTuning.modifierSpaceLockDelay

    /// The scenarios of HotkeyProcessorTests, as input scripts.
    private static let scenarios: [ScenarioInput] = [
        .init(name: "hold, speak, release finalizes", steps: [.event(.hotkeyDown, 0), .event(.hotkeyUp, 2.5)]),
        .init(name: "release exactly at the hold threshold is a hold",
              steps: [.event(.hotkeyDown, 0), .event(.hotkeyUp, HotkeyTuning.holdThreshold)]),
        .init(name: "space while holding locks; press again stops",
              steps: [.event(.hotkeyDown, 0), .event(.spaceLock, 0.8), .event(.hotkeyUp, 1.2), .event(.hotkeyDown, 5)]),
        .init(name: "space lock works after a long hold", steps: [.event(.hotkeyDown, 0), .event(.spaceLock, 4.0)]),
        .init(name: "space in idle and when locked does nothing",
              steps: [.event(.spaceLock, 0), .event(.hotkeyDown, 1), .event(.spaceLock, 1.5), .event(.spaceLock, 2)]),
        .init(name: "esc cancels after a space lock",
              steps: [.event(.hotkeyDown, 0), .event(.spaceLock, 0.5), .event(.escDown, 2)]),
        .init(name: "quick space with a modifier hotkey is a system chord", spaceHold: modifierDelay,
              steps: [.event(.hotkeyDown, 0), .event(.spaceLock, 0.1), .event(.hotkeyUp, 0.2)]),
        .init(name: "deliberate space with a modifier hotkey locks", spaceHold: modifierDelay,
              steps: [.event(.hotkeyDown, 0), .event(.spaceLock, modifierDelay)]),
        .init(name: "timing-free key locks on an immediate space",
              steps: [.event(.hotkeyDown, 0), .event(.spaceLock, 0.01)]),
        .init(name: "short tap arms the double-tap timer, then hints", doubleTap: true,
              steps: [.event(.hotkeyDown, 0), .event(.hotkeyUp, 0.1), .event(.doubleTapTimeout, 0.7)]),
        .init(name: "short tap hints immediately by default",
              steps: [.event(.hotkeyDown, 0), .event(.hotkeyUp, 0.1)]),
        .init(name: "double tap locks, press again stops", doubleTap: true,
              steps: [.event(.hotkeyDown, 0), .event(.hotkeyUp, 0.1), .event(.hotkeyDown, 0.3),
                      .event(.hotkeyUp, 0.4), .event(.hotkeyDown, 5.0), .event(.hotkeyUp, 5.1)]),
        .init(name: "locked ignores typing and stale timers", doubleTap: true,
              steps: [.event(.hotkeyDown, 0), .event(.hotkeyUp, 0.1), .event(.hotkeyDown, 0.3),
                      .event(.hotkeyUp, 0.4), .event(.otherKeyDown, 2), .event(.doubleTapTimeout, 3)]),
        .init(name: "esc while holding",
              steps: [.event(.hotkeyDown, 0), .event(.escDown, 1), .event(.hotkeyUp, 1.2)]),
        .init(name: "esc during the double-tap window", doubleTap: true,
              steps: [.event(.hotkeyDown, 0), .event(.hotkeyUp, 0.1), .event(.escDown, 0.2)]),
        .init(name: "esc while locked", doubleTap: true,
              steps: [.event(.hotkeyDown, 0), .event(.hotkeyUp, 0.1), .event(.hotkeyDown, 0.3),
                      .event(.hotkeyUp, 0.4), .event(.escDown, 2)]),
        .init(name: "typing early in a hold aborts",
              steps: [.event(.hotkeyDown, 0), .event(.otherKeyDown, 0.5), .event(.hotkeyUp, 0.6)]),
        .init(name: "typing after the interruption window keeps recording",
              steps: [.event(.hotkeyDown, 0), .event(.otherKeyDown, 1.5), .event(.hotkeyUp, 3)]),
        .init(name: "typing during the double-tap window aborts", doubleTap: true,
              steps: [.event(.hotkeyDown, 0), .event(.hotkeyUp, 0.1), .event(.otherKeyDown, 0.2)]),
        .init(name: "typing late in the double-tap window cancels", doubleTap: true,
              steps: [.event(.hotkeyDown, 0), .event(.hotkeyUp, 0.9), .event(.otherKeyDown, 1.2)]),
        .init(name: "new session after a hint", doubleTap: true,
              steps: [.event(.hotkeyDown, 0), .event(.hotkeyUp, 0.1), .event(.doubleTapTimeout, 0.6),
                      .event(.hotkeyDown, 1.0)]),
        .init(name: "slow second tap starts a new session", doubleTap: true,
              steps: [.event(.hotkeyDown, 0), .event(.hotkeyUp, 0.1), .event(.doubleTapTimeout, 0.61),
                      .event(.hotkeyDown, 0.8)]),
        .init(name: "stray events in idle are inert",
              steps: [.event(.hotkeyUp, 0), .event(.escDown, 1), .event(.otherKeyDown, 2), .event(.doubleTapTimeout, 3)]),
        .init(name: "lock released when the session ends elsewhere",
              steps: [.event(.hotkeyDown, 0), .event(.spaceLock, 0.5), .event(.hotkeyUp, 0.8),
                      .sessionEnded(press: 1), .event(.hotkeyDown, 5)]),
        .init(name: "lock released while the key is held leaves its release inert",
              steps: [.event(.hotkeyDown, 0), .event(.spaceLock, 0.5), .sessionEnded(press: 1),
                      .event(.hotkeyUp, 0.8), .event(.hotkeyDown, 2)]),
        .init(name: "pending second tap is dropped and its timer disarmed", doubleTap: true,
              steps: [.event(.hotkeyDown, 0), .event(.hotkeyUp, 0.1), .sessionEnded(press: 1),
                      .event(.doubleTapTimeout, 0.6)]),
        .init(name: "a held press goes inert when its session ends, and a space is just a space",
              steps: [.event(.hotkeyDown, 0), .sessionEnded(press: 1), .event(.spaceLock, 0.5),
                      .event(.hotkeyUp, 1), .event(.hotkeyDown, 2)]),
        .init(name: "a session-ended notice for an earlier press is ignored",
              steps: [.event(.hotkeyDown, 0), .event(.spaceLock, 0.5), .event(.hotkeyUp, 0.8),
                      .event(.hotkeyDown, 2), .event(.hotkeyUp, 2.1), .event(.hotkeyDown, 3),
                      .sessionEnded(press: 1), .event(.hotkeyUp, 5)]),
        .init(name: "a reset for an earlier press is ignored",
              steps: [.event(.hotkeyDown, 0), .event(.hotkeyUp, 0.1), .event(.hotkeyDown, 1),
                      .reset(press: 1), .event(.hotkeyUp, 3)]),
        .init(name: "a reset for the live press drops it",
              steps: [.event(.hotkeyDown, 0), .reset(press: 1), .event(.spaceLock, 0.5),
                      .event(.hotkeyUp, 1), .event(.hotkeyDown, 2)]),
        .init(name: "a repeated down while pressed is ignored",
              steps: [.event(.hotkeyDown, 0), .event(.hotkeyDown, 0.1), .event(.hotkeyUp, 1)]),
    ]

    private static func name(of event: HotkeyProcessor.Event) -> String {
        switch event {
        case .hotkeyDown: return "hotkeyDown"
        case .hotkeyUp: return "hotkeyUp"
        case .escDown: return "escDown"
        case .otherKeyDown: return "otherKeyDown"
        case .spaceLock: return "spaceLock"
        case .doubleTapTimeout: return "doubleTapTimeout"
        }
    }

    private static func name(of intent: HotkeyIntent) -> String {
        switch intent {
        case .begin: return "begin"
        case .lockIn: return "lockIn"
        case .finalize: return "finalize"
        case .cancel: return "cancel"
        case .shortTapHint: return "shortTapHint"
        case .abortAccidental: return "abortAccidental"
        }
    }

    func testHotkeyGrammarVectorMatchesSwift() throws {
        let generated = HotkeyVector(scenarios: Self.scenarios.map { input in
            var processor = HotkeyProcessor()
            processor.doubleTapLockEnabled = input.doubleTap
            processor.spaceLockMinimumHold = input.spaceHold
            let steps = input.steps.map { step -> HotkeyVector.Step in
                let effects: HotkeyProcessor.Effects
                var vectorStep = HotkeyVector.Step(
                    expect: .init(disarmTimer: false, isSessionActive: false, isKeyHeld: false, press: 0)
                )
                switch step {
                case let .event(event, at):
                    effects = processor.handle(event, at: at)
                    vectorStep.event = Self.name(of: event)
                    vectorStep.at = at
                case let .sessionEnded(press):
                    effects = processor.sessionEnded(press: press)
                    vectorStep.sessionEndedPress = press
                case let .reset(press):
                    processor.reset(press: press)
                    var none = HotkeyProcessor.Effects()
                    none.press = processor.press
                    effects = none
                    vectorStep.resetPress = press
                }
                precondition(effects.intents.count <= 1, "the vector format carries at most one intent per step")
                vectorStep.expect = .init(
                    intent: effects.intents.first.map(Self.name(of:)),
                    armTimer: effects.armTimer,
                    disarmTimer: effects.disarmTimer,
                    isSessionActive: processor.isSessionActive,
                    isKeyHeld: processor.isKeyHeld,
                    press: effects.press
                )
                return vectorStep
            }
            return .init(
                name: input.name, doubleTapLockEnabled: input.doubleTap,
                spaceLockMinimumHold: input.spaceHold, steps: steps
            )
        })
        try SharedVectors.check("hotkey-grammar.json", generated: generated)
    }
}
