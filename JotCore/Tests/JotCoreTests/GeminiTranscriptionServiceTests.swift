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

/// The F9a second chance: one re-send after an empty answer on real audio.
/// Only a SUCCESSFUL empty answer may become `.emptyTranscript` — that error
/// routes to the silence path, which can discard the recording.
final class EmptyTranscriptSecondChanceTests: XCTestCase {

    final class Counter: @unchecked Sendable { var value = 0 }

    private func run(
        duration: Double = 3.0,
        primary: String = "",
        resend: Result<String, TranscriptionError>,
        resendCalls: Counter? = nil
    ) async throws -> String {
        try await GeminiTranscriptionService.transcriptWithSecondChance(
            durationSeconds: duration,
            primary: { primary },
            resend: {
                resendCalls?.value += 1
                return try resend.get()
            }
        )
    }

    private func assertThrows(_ expected: TranscriptionError, resend: TranscriptionError,
                              file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await run(resend: .failure(resend))
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? TranscriptionError, expected, file: file, line: line)
        }
    }

    /// The bug: going offline between the two sends used to read as "empty",
    /// which sent the dictation down the silence path instead of the retry queue.
    func testResendErrorsPropagateInsteadOfReadingAsEmpty() async {
        await assertThrows(.offline, resend: .offline)
        await assertThrows(.timeout, resend: .timeout)
        await assertThrows(.auth, resend: .auth)
        await assertThrows(.rateLimitedTransient, resend: .rateLimitedTransient)
        await assertThrows(.rateLimitedDaily, resend: .rateLimitedDaily)
        await assertThrows(.network("reset"), resend: .network("reset"))
    }

    func testSuccessfulEmptyResendIsEmptyTranscript() async {
        await assertThrows(.emptyTranscript, resend: .emptyTranscript)
        do {
            _ = try await run(resend: .success("  \n"))
            XCTFail("whitespace is empty")
        } catch {
            XCTAssertEqual(error as? TranscriptionError, .emptyTranscript)
        }
    }

    func testResendThatHearsSomethingWins() async throws {
        let text = try await run(resend: .success("  hello there \n"))
        XCTAssertEqual(text, "hello there")
    }

    func testNonEmptyPrimaryNeverResends() async throws {
        let calls = Counter()
        let text = try await run(primary: " hi ", resend: .failure(.offline), resendCalls: calls)
        XCTAssertEqual(text, "hi")
        XCTAssertEqual(calls.value, 0)
    }

    /// Too short to hold a word: no second round-trip, straight to empty.
    func testShortClipSkipsTheResend() async {
        let calls = Counter()
        do {
            _ = try await run(duration: 0.5, resend: .success("x"), resendCalls: calls)
            XCTFail("expected emptyTranscript")
        } catch {
            XCTAssertEqual(error as? TranscriptionError, .emptyTranscript)
        }
        XCTAssertEqual(calls.value, 0)
    }
}
