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

/// Learning from the user's fixes as a shared vector: EditLearner's diff, the
/// evidence rules, and what a fix made in History does to the Dictionary.
@MainActor
final class SharedVectorLearningTests: XCTestCase {

    struct LearningVector: Codable, Equatable {
        struct Correction: Codable, Equatable {
            var wrong: String
            var right: String
            var kind: String
        }
        struct Diff: Codable, Equatable {
            var name: String
            var inserted: String
            var contextBefore: String
            var window: String
            var clipped: Bool
            var explicit: Bool
            var expect: [Correction]
        }
        struct Distance: Codable, Equatable {
            var lhs: String
            var rhs: String
            var distance: Int
        }
        struct EvidenceStep: Codable, Equatable {
            /// "record" (a field re-read), "explicit" (a History fix) or "decline" (undo).
            var action: String
            var corrections: [Correction]
            var term: String?
            /// Seconds after a fixed epoch.
            var at: Double
            var expectLearned: [Correction]
            var expectPending: Int
        }
        struct EvidenceCase: Codable, Equatable {
            var name: String
            var steps: [EvidenceStep]
        }
        struct Entry: Codable, Equatable {
            var term: String
            var misspelling: String?
            var source: String
            var enforceCasing: Bool?
        }
        struct FixStep: Codable, Equatable {
            /// "fix" (save a corrected transcript), "edit" (change the spelling) or "undo" (the last thing learned).
            var action: String
            var original: String?
            var corrected: String?
            /// The learned notice's headline; nil when nothing was learned.
            var expectHeadline: String?
            var expectDictionary: [Entry]
        }
        struct FixCase: Codable, Equatable {
            var name: String
            var existing: [String]
            var steps: [FixStep]
        }
        /// The stand-in lexicon every case runs with, so neither port's system
        /// spell checker decides anything here.
        var ordinaryWords: [String]
        var stopwords: [String]
        var corrections: [Diff]
        var editDistance: [Distance]
        var evidence: [EvidenceCase]
        var fixes: [FixCase]
    }

    private nonisolated static let ordinaryWords = learningVectorLexicon
    private nonisolated static let learner = EditLearner(isOrdinaryWord: { learningVectorLexicon.contains($0) })
    private static let epoch = Date(timeIntervalSince1970: 1_780_000_000)
    private static let context = "notes from standup: "

    private static func encode(_ correction: LearnedCorrection) -> LearningVector.Correction {
        .init(wrong: correction.wrong, right: correction.right, kind: correction.kind.rawValue)
    }

    private static func decode(_ correction: LearningVector.Correction) -> LearnedCorrection {
        LearnedCorrection(wrong: correction.wrong, right: correction.right, kind: correction.kind == "casing" ? .casing : .spelling)
    }

    /// (name, inserted, contextBefore, field now, clipped, explicit)
    private static let diffInputs: [(String, String, String, String, Bool, Bool)] = [
        ("casing fix", "we should move to kubernetes soon", context, context + "we should move to Kubernetes soon", false, false),
        ("spelling swap", "ping Amar about it", context, context + "ping Ammaar about it", false, false),
        ("transposition", "the Kubernetse cluster", context, context + "the Kubernetes cluster", false, false),
        ("punctuation is not the word", "it runs on grpc.", context, context + "it runs on gRPC.", false, false),
        ("one word, no anchors", "kubernetes", context, context + "Kubernetes and then some", false, false),
        ("split word joined", "push it to git hub today", context, context + "push it to GitHub today", false, false),
        ("mishearing anchored both sides", "deploy the cooper netties cluster", context, context + "deploy the Kubernetes cluster", false, false),
        ("mishearing at unclipped end", "deploy the cooper netties", context, context + "deploy the Kubernetes", false, false),
        ("mishearing with trailing words", "deploy the cooper netties", context, context + "deploy the Kubernetes and more", false, false),
        ("mishearing in clipped window", "deploy the cooper netties", context, context + "deploy the Kubernetes ", true, false),
        ("unrelated words swapped", "deploy the big red cluster", context, context + "deploy the Kubernetes cluster", false, false),
        ("stopword", "teh plan is fine", context, context + "the plan is fine", false, false),
        ("ordinary word", "I will recieve it", context, context + "I will receive it", false, false),
        ("ordinary word capitalised", "meeting at noon", context, context + "Meeting at noon", false, false),
        ("ordinary word capitalised explicit", "meeting at noon", "", "Meeting at noon", false, true),
        ("number", "meet at 1030 tomorrow", context, context + "meet at 1045 tomorrow", false, false),
        ("time of day", "meet at 3pm tomorrow", context, context + "meet at 3PM tomorrow", false, false),
        ("digit brand acronym", "turn on 2fa now", context, context + "turn on 2FA now", false, false),
        ("digit brand merge", "open one password now", context, context + "open 1Password now", false, false),
        ("short acronym", "use the ui kit", context, context + "use the UI kit", false, false),
        ("short lowercase swap", "use the ab kit", context, context + "use the cd kit", false, false),
        ("symbol casing", "write c++ today", context, context + "write C++ today", false, false),
        ("symbol spoken merge c++", "write c plus plus", context, context + "write C++", false, false),
        ("symbol spoken merge c#", "write c sharp", context, context + "write C#", false, false),
        ("symbol spoken merge .net", "built on dot net", context, context + "built on .NET", false, false),
        ("whole word swap", "feed the cat later", context, context + "feed the dog later", false, false),
        ("rewritten sentence", "please send the deck to the team before friday", context,
         context + "deck is postponed, I will tell everyone on Monday", false, false),
        ("context moved", "move to kubernetes", context, "NOTES FROM STANDUP: move to Kubernetes", false, false),
        ("text deleted", "kubernetes", context, context, false, false),
        ("clipped fragment", "ask amar", context, context + "ask Kubern", true, false),
        ("unchanged", "deploy to Kubernetes", context, context + "deploy to Kubernetes and more", false, false),
        ("accents", "flying to zurich soon", context, context + "flying to Zürich soon", false, false),
        ("accented casing", "thanks émilie", context, context + "thanks Émilie", false, false),
        ("emoji in context", "ship kubernetes", "done 🎉🎉 next: ", "done 🎉🎉 next: ship Kubernetes", false, false),
        ("inner connectors", "we use node.js and e-mail", context, context + "we use Node.js and E-mail", false, false),
        ("too many fixes", "alpha bravo charlie delta", context, context + "Alpha Bravo Charlie Delta", false, false),
        ("history fix, no context", "ask Mansur about the release", "", "ask Mansour about the release", false, true),
        ("ordinary wrong form to brand", "thanks to clod for the build", "", "thanks to Claude for the build", false, false),
        ("brand casing auto skipped", "ask claude for the build", "", "ask Claude for the build", false, false),
        ("brand casing explicit learned", "ask claude for the build", "", "ask Claude for the build", false, true),
        ("multi-word proper name", "use apple speech today", "", "use Apple Speech today", false, false),
        ("split to proper name", "ask openai today", "", "ask Open AI today", false, false),
        ("ordinary split rejected", "thanks alot today", "", "thanks a lot today", false, false),
        ("sentence start greeting not glued", "hello kubernetes", "", "Hello Kubernetes", false, true),
        ("stray capital in an ordinary word", "we like receive forms", "", "we like rEceive forms", false, false),
        ("two leading capitals in an ordinary word", "we like receive forms", "", "we like REceive forms", false, false),
        ("two leading capitals in a spelling fix", "we like recieve forms", "", "we like REceive forms", false, false),
        ("ordinary compound brand", "written in typescript today", "", "written in TypeScript today", false, false),
        ("stray capital explicit", "we like receive forms", "", "we like rEceive forms", false, true),
        ("same spelling key twice", "ask Mansur about mansur today", "", "ask Mansour about Mansour today", false, false),
        ("same fix twice", "kubernetes and kubernetes", "", "Kubernetes and Kubernetes", false, false),
    ]

    private static let distanceInputs: [(String, String)] = [
        ("", "abc"), ("abc", ""), ("kubernetes", "kubernetse"), ("amar", "ammaar"),
        ("cat", "dog"), ("zurich", "zürich"), ("githubb", "github"), ("ab", "ba"),
    ]

    private static let casing = LearningVector.Correction(wrong: "kubernetes", right: "Kubernetes", kind: "casing")
    private static let swap = LearningVector.Correction(wrong: "amar", right: "Ammaar", kind: "spelling")
    private static let swapCapitalised = LearningVector.Correction(wrong: "Amar", right: "Ammaar", kind: "spelling")

    /// (name, [(action, corrections, term, at)])
    private static let evidenceInputs: [(String, [(String, [LearningVector.Correction], String?, Double)])] = [
        ("casing learns at once", [("record", [casing], nil, 0)]),
        ("spelling needs two sightings", [("record", [swap], nil, 0), ("record", [swap], nil, 60)]),
        ("wrong form matched case-insensitively", [("record", [swapCapitalised], nil, 0), ("record", [swap], nil, 60)]),
        ("one credit per key per observation", [
            ("record", [swapCapitalised, swap], nil, 0),
            ("record", [swap, swapCapitalised], nil, 60),
            ("explicit", [swapCapitalised, swap], nil, 120),
        ]),
        ("declined is never learned", [("decline", [], "kubernetes", 0), ("record", [casing], nil, 10), ("explicit", [casing], nil, 20)]),
        ("decline clears pending", [("record", [swap], nil, 0), ("decline", [], "AMMAAR", 10), ("record", [swap], nil, 20)]),
        ("stale evidence expires", [("record", [swap], nil, 0), ("record", [swap], nil, 30 * 86_400 + 60)]),
        ("evidence just inside the window", [("record", [swap], nil, 0), ("record", [swap], nil, 30 * 86_400)]),
        ("explicit learns at once and clears pending", [("record", [swap], nil, 0), ("explicit", [swap], nil, 10), ("record", [swap], nil, 20)]),
    ]

    /// (name, existing manual terms, [(action, original, corrected)])
    private static let fixInputs: [(String, [String], [(String, String?, String?)])] = [
        ("spelling fix learns with its rule", [], [("fix", "ask Mansur about the release", "ask Mansour about the release")]),
        ("undo preserves a later spelling", ["Mansour"], [
            ("fix", "ask Mansur today", "ask Mansour today"),
            ("edit", "Mansour", "Mansoor"),
            ("undo", nil, nil),
        ]),
        ("undo declines", [], [
            ("fix", "ask Mansur today", "ask Mansour today"),
            ("undo", nil, nil),
            ("fix", "ask Mansur today", "ask Mansour today"),
        ]),
        ("casing fix turns on an existing entry", ["Kubernetes"], [
            ("fix", "deploy to kubernetes", "deploy to Kubernetes"),
            ("undo", nil, nil),
            ("fix", "deploy to kubernetes", "deploy to Kubernetes"),
        ]),
        ("casing fix of a new term", [], [("fix", "we use grpc daily", "we use gRPC daily")]),
        ("ordinary wrong form keeps no rule", [], [("fix", "thanks to clod for the build", "thanks to Claude for the build")]),
        ("joined words keep their rule", [], [("fix", "push it to git hub today", "push it to GitHub today")]),
        ("rewrite learns nothing", [], [("fix", "we should ship the new build on Friday", "Deployment is postponed until further notice")]),
        ("existing term differently cased is left alone", ["KUBERNETES"], [("fix", "deploy to kubernetes", "deploy to Kubernetes")]),
        ("spelling fix attaches rule to an existing entry", ["Mansour"], [
            ("fix", "ask Mansur about the release", "ask Mansour about the release"),
            ("undo", nil, nil),
            ("fix", "ask Mansur about the release", "ask Mansour about the release"),
        ]),
        ("wrong form that is the user's own term is left alone", ["OpenAI"], [("fix", "ask openai today", "ask Open AI today")]),
        ("spelling fix leaves differently cased entry alone", ["MANSOUR"], [
            ("fix", "ask Mansur about the release", "ask Mansour about the release"),
        ]),
    ]

    private func generate() throws -> LearningVector {
        let learner = Self.learner
        let diffs = Self.diffInputs.map { name, inserted, before, window, clipped, explicit in
            LearningVector.Diff(
                name: name, inserted: inserted, contextBefore: before, window: window, clipped: clipped, explicit: explicit,
                expect: learner.corrections(
                    inserted: inserted, contextBefore: before, window: window, windowIsClipped: clipped, explicit: explicit
                ).map(Self.encode)
            )
        }
        let distances = Self.distanceInputs.map { lhs, rhs in
            LearningVector.Distance(lhs: lhs, rhs: rhs, distance: EditLearner.editDistance(lhs, rhs))
        }
        let evidence = Self.evidenceInputs.map { name, steps in
            var state = LearningEvidence()
            return LearningVector.EvidenceCase(name: name, steps: steps.map { action, corrections, term, at in
                let decoded = corrections.map(Self.decode)
                var learned: [LearnedCorrection] = []
                switch action {
                case "record": learned = EditLearner.accumulate(decoded, into: &state, now: Self.epoch.addingTimeInterval(at))
                case "explicit": learned = EditLearner.acceptExplicit(decoded, into: &state)
                default: state.decline(term: term ?? "")
                }
                return .init(action: action, corrections: corrections, term: term, at: at,
                             expectLearned: learned.map(Self.encode), expectPending: state.pending.count)
            })
        }
        let fixes = try Self.fixInputs.map { name, existing, steps in try runFix(name: name, existing: existing, steps: steps) }
        return LearningVector(
            ordinaryWords: Self.ordinaryWords.sorted(),
            stopwords: EditLearner.stopwords.sorted(),
            corrections: diffs,
            editDistance: distances,
            evidence: evidence,
            fixes: fixes
        )
    }

    private func runFix(name: String, existing: [String], steps: [(String, String?, String?)]) throws -> LearningVector.FixCase {
        UserDefaults.standard.removeObject(forKey: "dictionaryEntries")
        let suite = "shared-vector-learning-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            UserDefaults.standard.removeObject(forKey: "dictionaryEntries")
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let dictionary = DictionaryStore()
        existing.forEach { dictionary.add(term: $0) }
        let coordinator = EditLearningCoordinator(
            reader: NoReader(), learner: Self.learner, evidence: LearningStore(defaults: defaults),
            dictionary: dictionary, isEnabled: { true }
        )
        var last: EditLearningCoordinator.Learned?
        let recorded = steps.map { action, original, corrected -> LearningVector.FixStep in
            var headline: String?
            if action == "fix", let original, let corrected {
                last = coordinator.learnFromFix(original: original, corrected: corrected)
                headline = last?.headline
            } else if action == "edit", let entry = last?.entries.first, let original {
                XCTAssertTrue(dictionary.update(id: entry.id, term: original, misspelling: corrected))
            } else if let learned = last {
                coordinator.undo(learned)
                last = nil
            }
            let entries = dictionary.entries().map {
                LearningVector.Entry(term: $0.term, misspelling: $0.misspelling, source: $0.source.rawValue, enforceCasing: $0.enforceCasing)
            }
            return .init(action: action, original: original, corrected: corrected, expectHeadline: headline, expectDictionary: entries)
        }
        return .init(name: name, existing: existing, steps: recorded)
    }

    func testLearningVectorMatchesSwift() throws {
        try SharedVectors.check("learning.json", generated: generate())
    }
}

private let learningVectorLexicon: Set<String> = [
    "receive", "typescript", "meeting", "cluster", "deploy", "great", "clod", "release", "build",
    "claude", "apple", "speech", "hello", "lot",
]

/// History fixes never read a field.
private struct NoReader: EditReading {
    func capture(inserted: String, expectedPID: pid_t?, bundleID: String?) async -> Result<InsertionObservation, CaptureMiss> {
        .failure(.unreadable)
    }
    func read(_ observation: InsertionObservation) async -> ObservedWindow? { nil }
    func isFocused(_ observation: InsertionObservation) async -> Bool { false }
}
