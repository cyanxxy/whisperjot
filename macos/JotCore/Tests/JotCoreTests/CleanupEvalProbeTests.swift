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

/// The cleanup eval against the live model — the automated answer to
/// CONTRIBUTING's "prompt changes need manual evidence in the PR".
///
/// Skipped unless opted in, so a normal build never spends anyone's quota:
///
///   JOT_CLEANUP_EVAL=1 GEMINI_API_KEY=... ./scripts/test.sh macos
///
/// While iterating on `PromptV1`, narrow it to one category:
///
///   JOT_CLEANUP_EVAL=1 JOT_CLEANUP_EVAL_CATEGORY=non-english GEMINI_API_KEY=... \
///     swift test --package-path macos/JotCore --filter CleanupEvalProbe
///
/// It runs the real `GeminiClient.cleanup` through the real `PromptV1` prompt
/// and scores the output against `shared/eval/cleanup.json`, then prints a
/// table. Paste that table into the PR.
final class CleanupEvalProbeTests: XCTestCase {

    /// Quality, not latency: the shipping path gives cleanup 1.5s and inserts
    /// the raw transcript when it misses, which is the right product call but
    /// would turn a slow response into a fake eval failure.
    private static let deadline: TimeInterval = 30

    private struct Score {
        var evalCase: CleanupEval.Case
        var output: String
        var problems: [String]
        var gateReason: String?
        var seconds: TimeInterval

        var passed: Bool { problems.isEmpty && gateReason == nil }
    }

    func testCleanupEvalAgainstTheLiveModel() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["JOT_CLEANUP_EVAL"] == "1", "cleanup eval not opted in")
        try XCTSkipUnless(env["GEMINI_API_KEY"] != nil, "GEMINI_API_KEY required for the cleanup eval")
        let key = env["GEMINI_API_KEY"]!
        let client = GeminiClient(apiKey: { key })
        let config = GeminiConfig()

        try await score(title: config.cleanupModel) { instructions, request in
            try await client.cleanup(
                prompt: instructions + "\n\n" + request, model: config.cleanupModel,
                endpoint: config.endpoint, deadline: Self.deadline
            )
        }
    }

    /// The same corpus against the model on this Mac, which needs no key:
    ///
    ///   JOT_CLEANUP_EVAL=ondevice swift test --package-path macos/JotCore --filter CleanupEvalProbe
    ///
    /// It goes through `AppleIntelligenceRewriter` itself, deadline included,
    /// so a case that is too slow fails here the way it would for a user.
    func testCleanupEvalAgainstTheOnDeviceModel() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["JOT_CLEANUP_EVAL"] == "ondevice", "on-device cleanup eval not opted in")
        let model = AppleIntelligenceRewriter()
        try XCTSkipUnless(model.isAvailable, "Apple Intelligence is not available on this Mac")

        try await score(title: model.modelID) { instructions, request in
            try await model.rewrite(instructions: instructions, request: request)
        }
    }

    private func score(
        title: String,
        rewrite: (_ instructions: String, _ request: String) async throws -> String
    ) async throws {
        let env = ProcessInfo.processInfo.environment
        var cases = CleanupEval.corpus.cases
        if let category = env["JOT_CLEANUP_EVAL_CATEGORY"] {
            cases = cases.filter { $0.category == category }
            try XCTSkipUnless(!cases.isEmpty, "no eval case in category \"\(category)\"")
        }

        // Sequential on purpose: the eval is a few dozen short calls, and a
        // burst is the one thing that turns a free-tier key into red failures
        // that say nothing about the prompt.
        var scores: [Score] = []
        for evalCase in cases {
            let tone = try XCTUnwrap(evalCase.toneCategory, "\(evalCase.id): bad tone")
            let response: String
            let started = Date()
            do {
                response = try await rewrite(
                    PromptV1.cleanupInstructions(tone: tone), PromptV1.cleanupRequest(raw: evalCase.raw)
                )
            } catch {
                scores.append(Score(
                    evalCase: evalCase, output: "",
                    problems: ["request failed: \(error)"], gateReason: nil,
                    seconds: Date().timeIntervalSince(started)
                ))
                continue
            }
            // Score what the pipeline would actually insert, artifacts stripped
            // and the gate applied — not the raw completion.
            let output = ValidationGate.stripArtifacts(response)
            let verdict = ValidationGate.validate(raw: evalCase.raw, cleaned: output)
            scores.append(Score(
                evalCase: evalCase,
                output: output,
                problems: CleanupEval.failures(of: output, for: evalCase),
                gateReason: verdict.accepted ? nil : verdict.reason,
                seconds: Date().timeIntervalSince(started)
            ))
        }

        report(scores, title: title)

        // A known gap documents something the prompt does not promise yet, so
        // it is reported and never fails the build. Everything else is a
        // regression in the thing users actually feel.
        let regressions = scores.filter { !$0.passed && $0.evalCase.knownGap == nil }
        XCTAssertTrue(regressions.isEmpty, """
            \(regressions.count) of \(scores.count) eval cases regressed:
            \(regressions.map { "  \($0.evalCase.id): \($0.problems.joined(separator: "; "))\($0.gateReason.map { " [gate: \($0)]" } ?? "")" }.joined(separator: "\n"))
            """)
    }

    private func report(_ scores: [Score], title: String) {
        let scored = scores.filter { $0.evalCase.knownGap == nil }
        let passed = scored.filter(\.passed).count
        let rate = scored.isEmpty ? 1 : Double(passed) / Double(scored.count)

        let times = scores.map(\.seconds).sorted()
        print("\n── cleanup eval: \(title) ──────────────────────────────────────")
        print(String(format: "%d/%d scored cases passed (%.0f%%)", passed, scored.count, rate * 100))
        if let slowest = times.last {
            print(String(format: "  median %.2fs, slowest %.2fs", times[times.count / 2], slowest))
        }

        var seen = Set<String>()
        let categories = scores.map(\.evalCase.category).filter { seen.insert($0).inserted }
        for category in categories {
            let group = scores.filter { $0.evalCase.category == category && $0.evalCase.knownGap == nil }
            guard !group.isEmpty else { continue }
            print("  \(category): \(group.filter(\.passed).count)/\(group.count)")
        }

        for score in scores where !score.passed {
            let tag = score.evalCase.knownGap == nil ? "FAIL" : "GAP "
            print("\n[\(tag)] \(score.evalCase.id) [\(score.evalCase.language)/\(score.evalCase.category)]")
            print("  raw:    \(score.evalCase.raw)")
            print("  got:    \(score.output)")
            print("  wanted: \(score.evalCase.reference)")
            if !score.problems.isEmpty { print("  why:    \(score.problems.joined(separator: "; "))") }
            if let reason = score.gateReason { print("  gate:   REJECTED (\(reason)) — the user would get the raw transcript") }
            if let gap = score.evalCase.knownGap { print("  gap:    \(gap)") }
        }
        print("──────────────────────────────────────────────────────────────\n")
    }
}
