// Copyright 2026 Mansour Damanpak
// SPDX-License-Identifier: Apache-2.0

// Supply the receipt fields used by PracticeAttempt. No TCC, SQLite,
// clipboard, current time, real UI or delayed tasks in this replay.
enum SessionMeta {
    /* statuses */
}

public struct DictationRecord {
    let id: String
    let cleanedTranscript: String?
    let targetAppBundleID = "test.setup"
    let rawTranscript: String? = nil
    let isPartial = false
    let errorCode: String? = nil
    let status = "inserted"
}

private final class Records {
    var rows = [String: DictationRecord]()
}

final class PracticeProbe {
    /* practice types */

    private let records = Records()
    private lazy var attempt = PracticeAttempt(appID: "test.setup") { [records] in records.rows[$0] }
    private var practice = Practice.waiting
    private var text = ""
    private let a = UUID(), b = UUID(), old = UUID(), other = UUID()

    /* update */
    /* hint */

    private func run(_ event: Character) -> Character {
        switch event {
        case "R":
            attempt.reset()
            practice = .waiting
            text = ""
        case "A", "B":
            attempt.started(id: event == "A" ? a : b, target: "test.setup")
        case "X":
            attempt.started(id: other, target: "elsewhere")
        case "1", "2":
            text = event == "1" ? "first" : "second"
            checkAttempt()
        case "a", "b", "p":
            let id = (event == "a" ? a : (event == "b" ? b : old)).uuidString
            let words = event == "a" ? "first" : event == "b" ? "second" : "past"
            records.rows[id] = DictationRecord(id: id, cleanedTranscript: words)
            checkAttempt()
        case "H":
            reportIfStillUnplaced(a)
            if case .trouble = practice { return "!" }
        default: preconditionFailure("unknown practice event")
        }
        if case .landed(let result) = practice { return result.written == "first" ? "a" : "b" }
        if let id = attempt.pendingHint { return id == a ? "A" : (id == b ? "B" : "?") }
        return "-"
    }

    func verify(_ path: String) throws {
        var count = 0
        let cases = try String(contentsOfFile: path, encoding: .utf8)
        for row in cases.split(separator: "\n") {
            let pair = row.split(separator: " ")
            attempt.leave()
            records.rows.removeAll()
            attempt.started(id: old, target: "test.setup")
            attempt.reset()
            practice = .waiting
            text = ""
            let actual = String(pair[0].map(run))
            guard actual == pair[1] else {
                print("FAIL practice: \(pair[0]) produced \(actual), expected \(pair[1])")
                exit(1)
            }
            count += 1
        }
        precondition(count > 0)
        print("PASS practice: \(count) Swift receipt, field, reset and late-hint schedules")
    }
}
