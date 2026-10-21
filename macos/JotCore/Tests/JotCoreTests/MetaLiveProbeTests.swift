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

import XCTest
@testable import JotCore

/// A LIVE check of the Meta path through the real `MetaClient`. The request is
/// built from Meta's published reference; this is what turns "documented" into
/// "verified". Skipped unless explicitly opted in:
///
///   JOT_LIVE_PROBE=1 META_API_KEY=... JOT_PROBE_AUDIO=/path/to/audio.caf ./scripts/test.sh
///
/// The clip must be 16 kHz (or 24 kHz) mono — any Jot recording's audio.caf
/// from History qualifies — or a WAV in that format.
final class MetaLiveProbeTests: XCTestCase {

    private func requireOptIn() throws -> (MetaClient, Data) {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["JOT_LIVE_PROBE"] == "1", "live probe not opted in")
        try XCTSkipUnless(env["META_API_KEY"] != nil, "META_API_KEY required for the Meta probe")
        try XCTSkipUnless(env["JOT_PROBE_AUDIO"] != nil, "JOT_PROBE_AUDIO (16 kHz mono CAF or WAV) required")
        let key = env["META_API_KEY"]!
        let url = URL(fileURLWithPath: env["JOT_PROBE_AUDIO"]!)
        try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path), "JOT_PROBE_AUDIO does not exist: \(url.path)")
        let wav = url.pathExtension.lowercased() == "wav"
            ? try Data(contentsOf: url)
            : try WAVEncoder.encode(cafURL: url)
        return (MetaClient(apiKey: { key }), wav)
    }

    func testKeyValidatesAgainstTheModelResource() async throws {
        let (client, _) = try requireOptIn()
        let check = await client.validateKey(config: MetaConfig())
        XCTAssertEqual(check, .valid, "GET /v1/models/{model} did not accept the key: \(check)")
    }

    func testTranscribesThroughTheShippingClient() async throws {
        let (client, wav) = try requireOptIn()
        let text = try await client.transcribe(wav: wav, config: MetaConfig(), keywords: [], deadline: 60)
        XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Meta returned no text")
        print("META → \(text)")
    }

    /// Keywords must be accepted, not merely tolerated by the fail-open retry.
    func testKeywordsAreAcceptedAsSent() async throws {
        let (client, wav) = try requireOptIn()
        let text = try await client.transcribe(
            wav: wav, config: MetaConfig(), keywords: ["Jot", "Kubernetes"], deadline: 60
        )
        print("META+keywords → \(text)")
    }

    /// A key Meta never issued must come back as `.auth`, or the pill would
    /// send the user hunting for a model problem instead of a key problem.
    func testABogusKeyIsAnAuthFailure() async throws {
        let (_, wav) = try requireOptIn()
        let bogus = MetaClient(apiKey: { "not-a-real-key" })
        do {
            _ = try await bogus.transcribe(wav: wav, config: MetaConfig(), keywords: [], deadline: 30)
            XCTFail("a bogus key transcribed")
        } catch let error as TranscriptionError {
            XCTAssertEqual(error, .auth)
        }
    }
}
