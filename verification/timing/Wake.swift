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

private enum TranscriptionError: Error { case refused, invalidFixture }

@MainActor
private final class ClockedHTTP {
    var now: Duration = .zero
    var budgets = [Int]()
    var waits = [Int]()
    let elapsed: Int
    let hint: Int
    let extra: Int

    init(elapsed: Int, hint: Int, extra: Int) {
        self.elapsed = elapsed
        self.hint = hint
        self.extra = extra
    }

    /* production */

    func pause(nanoseconds: UInt64) async throws {
        waits.append(Int(nanoseconds / 1_000_000))
        now += .nanoseconds(nanoseconds) + .milliseconds(extra)
    }

    func send(_ url: URL, body: Data, contentType: String, deadline: Double,
              authorization: (@Sendable () throws -> [String: String])?) async throws -> (Data, HTTPURLResponse) {
        budgets.append(Int((deadline * 1000).rounded()))
        if budgets.count == 1 { now += .milliseconds(elapsed) }
        guard let reply = HTTPURLResponse(url: url, statusCode: budgets.count == 1 ? 429 : 200,
                                          httpVersion: "HTTP/1.1", headerFields: ["Retry-After": String(hint)]) else {
            throw TranscriptionError.invalidFixture
        }
        return (body, reply)
    }

    func failure(_ status: Int, _ data: Data, label: String,
                 _ map: (Int, Data) -> TranscriptionError) -> TranscriptionError {
        map(status, data)
    }
}

@main
struct Wake {
    static func main() async throws {
        guard let url = URL(string: "https://fixture.invalid/post") else { throw TranscriptionError.invalidFixture }
        var cases = 0, admitted = 0, expired = 0, sent = 0, other = 0
        for elapsed in [0, 1000, 23999, 24000, 26999, 29000, 29999, 30000, 30001, 31000, 31999] {
            for hint in 0...9 {
                for extra in [0, 1, 999, 1000, 2000, 60000] {
                    let http = ClockedHTTP(elapsed: elapsed, hint: hint, extra: extra)
                    do {
                        _ = try await http.post(url, body: Data([1]), contentType: "audio/wav", deadline: 32,
                                                label: "fixture", waitsOnce: { status, _ in status == 429 },
                                                error: { _, _ in .refused })
                    } catch TranscriptionError.refused {
                        // The recorded calls determine whether an expired resend was started.
                    }
                    cases += 1
                    let allowed = hint <= 8 && elapsed + hint * 1000 < 32000
                    let left = 32000 - elapsed - hint * 1000 - extra
                    if allowed { admitted += 1 }
                    if http.waits != (allowed ? [1000 * hint] : []) { other += 1 }
                    if allowed && left <= 0 {
                        expired += 1
                        if http.budgets == [32000, 0] { sent += 1 }
                        else if http.budgets != [32000] { other += 1 }
                    } else if http.budgets != (allowed ? [32000, left] : [32000]) {
                        other += 1
                    }
                }
            }
        }
        print("\(sent + other == 0 ? "PASS" : "FAIL") Mac retry wake: \(cases) schedules, \(admitted) admissible, \(sent)/\(expired) expired resends, \(other) other mismatches")
        if sent + other > 0 { exit(1) }
    }
}
