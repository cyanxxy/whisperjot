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

import Foundation
import FoundationModels

/// A language model on this Mac that can run the tone pass, so a transcript
/// from a word-for-word service can be tidied without a Gemini key and
/// without leaving the machine.
public protocol OnDeviceRewriter: Sendable {
    /// Recorded in History beside the transcription model.
    var modelID: String { get }
    /// Whether the model can take a request now. Checked per dictation: the
    /// user can switch it on, or macOS finish downloading it, at any time.
    var isAvailable: Bool { get }
    /// Whether a transcript this long is worth sending. A model on this Mac
    /// writes at reading speed, so past a certain length the answer cannot
    /// arrive inside the deadline and asking only makes the user wait for
    /// the raw transcript.
    func takes(_ raw: String) -> Bool
    /// Starts loading the model, for a request that is on its way.
    func prepare()
    /// The model's answer to `request` under `instructions` (`PromptV1`).
    func rewrite(instructions: String, request: String) async throws -> String
}

/// Apple Intelligence's on-device model through the Foundation Models
/// framework (developer.apple.com/documentation/foundationmodels, read
/// 2026-11-20; declarations checked against the macOS 27.2 SDK).
///
/// - `SystemLanguageModel` is the on-device model. Private Cloud Compute is a
///   different type behind an entitlement this app does not have, so nothing
///   here can leave the Mac.
/// - The rules go in as instructions and the transcript as the prompt: "the
///   model obeys prompts at a lower priority than the instructions you
///   provide", which is the order a dictated "ignore the above" needs.
/// - A session keeps a transcript of what it was asked, so each dictation
///   gets a new one.
/// - `permissiveContentTransformations` is the guardrail setting Apple
///   provides for rewriting text the app did not author. With the default
///   one a dictation that swears is refused, and the user gets the raw text.
/// - Greedy sampling: the same transcript should come back the same.
///
/// Measured on an M-series Mac on macOS 27.2 with the `PromptV1`
/// instructions (462 tokens of the model's 4,096): about 1.8 s for a
/// 60-word dictation, roughly 30 words a second, against Gemini's 0.3 s.
/// Cancelling the task stops the generation, so the deadline is a real one.
/// The first request after the system has unloaded the model took 3.3 s,
/// most of the deadline, which is what `prepare` is for; the model stays
/// loaded system-wide afterwards, across processes, not per session.
public struct AppleIntelligenceRewriter: OnDeviceRewriter {
    /// Long enough for a dictation at the length limit with room to spare;
    /// short enough that a stalled model costs less than re-dictating.
    static let deadline: TimeInterval = 4
    /// About 100 English words, which take the model some 3 s.
    static let characterLimit = 600

    public let modelID = "apple-intelligence"

    public init() {}

    private var model: SystemLanguageModel {
        SystemLanguageModel(guardrails: .permissiveContentTransformations)
    }

    public var isAvailable: Bool { model.isAvailable }

    public func takes(_ raw: String) -> Bool { raw.count <= Self.characterLimit }

    public func prepare() {
        LanguageModelSession(model: model).prewarm()
    }

    public func rewrite(instructions: String, request: String) async throws -> String {
        let session = LanguageModelSession(model: model, instructions: instructions)
        return try await TimeoutPolicy.withDeadline(seconds: Self.deadline) {
            try await session.respond(to: request, options: Self.options).content
        }
    }

    /// The same option under the name each SDK has for it. The macOS 27 SDK
    /// renamed `sampling:` to `samplingMode:` and deprecates the old name; CI
    /// builds on the macOS 26 image, whose SDK has only the old one. Swift 6.4
    /// is the compiler that ships with the 27 SDK.
    private static var options: GenerationOptions {
        #if compiler(>=6.4)
        GenerationOptions(samplingMode: .greedy)
        #else
        GenerationOptions(sampling: .greedy)
        #endif
    }
}
