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

import Synchronization
import XCTest
@testable import JotCore

@MainActor
final class CaptureVerificationTests: RetryFixture {
    private struct ConversionRefused: Error {}

    // Exhaust the first four conversion results, then give the recognizer
    // another full second. Any refused packet held nonzero input.
    func testEveryConversionPrefixThroughAutomaticReturn() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["JOT_VERIFY"] != "1", "Run scripts/verify.sh for capture faults")
        for mask in 0..<16 {
            for partial in [false, true] {
                try await dictate(mask: mask, partial: partial)
            }
        }
    }

    private func dictate(mask: Int, partial: Bool) async throws {
        let trace = "failures=\(String(mask, radix: 2)), partial=\(partial)"
        let input = Speech.samples(seconds: 1.4)
        let microphones = ScriptedMicrophones([.speaking(input)])
        let frameCount = 1_600
        var gaps = [Double]()
        var kept = [Int16]()
        for packet in 0..<14 {
            let samples = input[(packet * frameCount)..<((packet + 1) * frameCount)]
            if mask & (1 << packet) == 0 {
                kept += samples
            } else {
                XCTAssertTrue(samples.contains { $0 != 0 })
                let at = Double(kept.count) / 16_000
                if gaps.last != at { gaps.append(at) }
            }
        }
        let expected = kept.map { Float($0) / 32_768 }
        let service = ScriptedTranscription { url in
            let actual = try GGUFEngine.samples(of: url)
            XCTAssertTrue(actual.elementsEqual(expected), trace)
            return TranscriptionResult(rawTranscript: "words", cleanedTranscript: "words", modelID: "test", isPartial: partial)
        }
        let context = DictationContext(targetPID: 1)
        var inserted = [String]()
        var returns = 0
        let insertion = InsertionCoordinator(
            paster: PasteInserter(pasteboard: FakePasteboard(), restoreDelay: 1, waitsForRead: { true }) {
                XCTFail("Unexpected paste")
                return false
            },
            axInsert: { text, _ in inserted.append(text); return .landed },
            isSecureInputActive: { false }, frontmostApp: { context }, canPostKeystrokes: { true },
            submits: { true }, submitDelay: .zero, postReturn: { returns += 1; return true }
        )
        // Mutex.withLock, Swift Synchronization (checked 2026-12-26). The
        // microphone delivers on another queue. Record when listening began.
        let packets = Mutex(0)
        let engine = AudioCaptureEngine(makeGraph: { microphones.next() }) { converter, buffer, output in
            let index = packets.withLock { count in
                defer { count += 1 }
                return count
            }
            if mask & (1 << index) != 0 { throw ConversionRefused() }
            try AudioCaptureEngine.convertBuffer(converter, buffer, output)
        }
        let c = DictationCoordinator(
            audioFactory: { engine }, transcription: service, insertion: insertion, contextProvider: { context },
            noiseHandlingEnabled: { false }, currentProvider: { .gemini }, secureInputActive: { false }
        )
        var hearingAt = [Int]()
        var notices = [DictationCoordinator.MissingWords]()
        c.onFirstAudio = { hearingAt.append(packets.withLock { $0 }) }
        c.onWordsMissing = { notices.append($0) }
        let db = try XCTUnwrap(store)
        c.onSessionUpdate = { db.upsert(meta: $0, folder: $1) }
        XCTAssertTrue(c.handle(.begin), trace)
        let folder = try XCTUnwrap(c.activeSessionFolder)
        let limit = Date().addingTimeInterval(5)
        while !microphones.finished && Date() < limit && !c.state.isTerminal {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(microphones.finished, trace)
        c.handle(.finalize)
        while !c.state.isTerminal && Date() < limit { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(c.state, .done(.inserted), trace)
        XCTAssertEqual(packets.withLock { $0 }, 14, trace)
        XCTAssertEqual(hearingAt.count, 1, trace)
        XCTAssertEqual(service.callCount, 1, trace)
        XCTAssertEqual(inserted, ["words"], trace)
        let saved = try XCTUnwrap(SessionMeta.read(from: folder))
        XCTAssertEqual(saved.gapMarkers, gaps, trace)
        XCTAssertEqual(saved.isPartial, partial, trace)
        XCTAssertEqual(saved.rawTranscript, "words", trace)
        let expectedNotice: [DictationCoordinator.MissingWords] = partial ? [.modelStoppedEarly]
            : mask == 0 ? [] : [.microphoneDroppedOut]
        let detail = "\(trace), gap times=\(gaps), listening after \(hearingAt) conversions"
        XCTAssertEqual(notices, expectedNotice, detail)
        XCTAssertEqual(returns, expectedNotice.isEmpty ? 1 : 0, detail)
        XCTAssertTrue(db.deleteAll(removeFolders: true))
    }
}
