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

@MainActor
final class HistoryActionVerificationTests: RetryFixture {
    private func labels() throws -> [[String]] {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipIf(env["JOT_VERIFY"] != "1", "Run scripts/verify.sh for compiled History rules")
        let rows = try XCTUnwrap(env["JOT_HISTORY_RULES"]).split(separator: "\n").map {
            $0.split(separator: "|").map(String.init)
        }
        XCTAssertEqual(rows.count, 22)
        XCTAssertTrue(rows.allSatisfy { $0.count == 8 })
        return rows
    }

    private func queue() -> RetryQueue {
        RetryQueue(store: store, transcription: stub, isOnline: { true }, now: { [clock] in clock },
                   audioRetentionDays: { 0 }, currentProvider: { .gemini })
    }

    func testRetryControlsRequireAudioAfterRetention() async throws {
        let views = try labels()
        // SessionMeta stores ISO dates to whole seconds. Anchor the
        // one-day equality test at a representable stored timestamp.
        clock = Date(timeIntervalSince1970: 1_800_000_000)
        let retry = queue()
        var unavailable = [String]()
        let policies: [(Int, TimeInterval)] = [(-1, 60), (0, 172800), (1, 86399), (1, 86400), (1, 86401)]
        for status in [SessionMeta.Status.inserted, .copiedToClipboard, .awaitingChip, .heldSecure, .recovered] {
            for (days, age) in policies {
                let folder = try makeRow(status, transcript: "old", age: age)
                RetentionPolicy(audioRetentionDays: days).purgeExpiredAudio(recordingsRoot: recordings, now: clock)
                let audio = FileManager.default.fileExists(atPath: FileLayout.audioCAF(in: folder).path)
                XCTAssertEqual(audio, days == 0 || (days == 1 && age <= 86400))
                store.reindex()
                let shown = try XCTUnwrap(store.records().first)
                let view = try XCTUnwrap(views.first { $0[0] == shown.status && $0[3] == (audio ? "audio" : "gone") })
                let calls = stub.callCount
                let result = await retry.retrySingle(shown)
                XCTAssertEqual(stub.callCount - calls, audio ? 1 : 0)
                XCTAssertEqual(result, audio ? .recovered : .audioGone(hasText: true))
                XCTAssertEqual(meta(folder).rawTranscript, audio ? "hello" : "old")
                if (view[4] == "retry") != audio || (view[5] == "detail-retry") != audio {
                    unavailable.append("\(status), days=\(days), age=\(age), \(result)")
                }
                XCTAssertTrue(store.delete(id: shown.id, removeFolder: true))
            }
        }
        let folder = try makeRow(.failed, audio: false)
        let view = try XCTUnwrap(views.first { $0[0] == "failed" && $0[3] == "gone" })
        let result = await retry.retrySingle(record(folder))
        XCTAssertEqual(result, .audioGone(hasText: false))
        if view[4] == "retry" || view[5] == "detail-retry" { unavailable.append("failed without audio or text") }
        XCTAssertTrue(unavailable.isEmpty, "\(unavailable.count) of 26 cases offered unusable Retry. \(unavailable.prefix(2))")
    }

    func testMissingAudioSuppressesRetryInstructionsEvenWithSavedWords() throws {
        let views = try labels().filter { $0[3] == "gone" && ($0[0] == "queuedForRetry" || $0[1] == "empty") }
        XCTAssertEqual(views.count, 2)
        for view in views {
            XCTAssertEqual(view[4], "hidden")
            XCTAssertEqual(view[5], "hidden")
            XCTAssertEqual(view[6], view[1] == "empty" ? "timeline" : "Audio unavailable")
            XCTAssertFalse(view[7].contains("retries automatically"))
        }
    }

    func testAutomaticClaimsMatchEveryDrainTrigger() async throws {
        let views = try labels()
        let retry = queue()
        var errors = [String]()
        for view in views where view[0] == "queuedForRetry" && view[3] == "audio" {
            XCTAssertEqual(view[4], "retry")
            XCTAssertEqual(view[5], "detail-retry")
            let code = view[1]
            let service = view[2] == "-" ? nil : view[2]
            let allowed = code != "recovered" && (service == nil || service == "gemini")
            let titleWaitsForNetwork = view[6] == "Waiting for network"
            let detailPromisesRetry = view[7].contains("retries automatically")
            if !allowed {
                XCTAssertEqual(view[6], view[7])
                XCTAssertTrue(view[6].contains(code == "recovered" ? "Retry to transcribe" : "Retry to use Gemini"))
            }
            if titleWaitsForNetwork != allowed || detailPromisesRetry != allowed {
                errors.append("\(code), \(view[2]), automatic=\(allowed), list=\(view[6]), detail=\(view[7])")
            }
            for trigger in RetryQueue.DrainTrigger.allCases {
                let folder = try makeRow(.queuedForRetry, code: code)
                var initial = meta(folder)
                initial.provider = service
                XCTAssertTrue(initial.write(to: folder))
                store.upsert(meta: initial, folder: folder)
                let row = try XCTUnwrap(store.records().first)
                let calls = stub.callCount
                await retry.drain(trigger: trigger)
                XCTAssertEqual(stub.callCount - calls, allowed ? 1 : 0)
                XCTAssertEqual(meta(folder).status, allowed ? .recovered : .queuedForRetry)
                if !allowed {
                    XCTAssertEqual(meta(folder).provider, service)
                    let outcome = await retry.retrySingle(row)
                    XCTAssertEqual(outcome, .recovered)
                    XCTAssertEqual(stub.callCount - calls, 1)
                    XCTAssertEqual(meta(folder).provider, "gemini")
                }
                XCTAssertTrue(store.delete(id: row.id, removeFolder: true))
            }
        }
        XCTAssertTrue(errors.isEmpty, "\(errors.count) misleading statuses. \(errors)")
    }
}
