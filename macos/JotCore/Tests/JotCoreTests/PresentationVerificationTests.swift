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

import AppKit
import XCTest
@testable import JotCore

// Model an unsuccessful NSPasteboard.writeObjects after clearContents.
// The system can refuse the write after accepting provider registration.
// AppKit writeObjects and clearContents reference, checked 2026-12-26.
@MainActor
private final class RefusingBoard: PasteboardStore {
    let board = FakePasteboard()
    let refusal: Bool
    var writes = 0

    init(refusal: Bool) {
        self.refusal = refusal
        board.userCopy("before")
    }

    var changeCount: Int { board.changeCount }
    func readItems() -> [PasteInserter.ItemData] { board.readItems() }

    @discardableResult
    func replaceContents(with items: [PasteInserter.ItemData], ifUnchangedSince expected: Int?,
                         restoringOnFailure snapshot: [PasteInserter.ItemData]) -> Bool {
        writes += 1
        return board.replaceContents(with: refusal ? [] : items, ifUnchangedSince: expected) && !refusal
    }

    func replaceContents(with item: PasteInserter.ItemData, promising text: String,
                         restoringOnFailure snapshot: [PasteInserter.ItemData], onRead: @escaping @MainActor () -> Void) -> Bool? {
        writes += 1
        if refusal {
            board.replaceContents(with: [])
            return nil
        }
        return board.replaceContents(with: item, promising: text, restoringOnFailure: snapshot, onRead: onRead)
    }
}

@MainActor
final class PresentationVerificationTests: RetryFixture {
    private enum Route: CaseIterable { case direct, secure, copy, refusedKey, fixedDelay, promised }

    func testEveryMenuStateAndSetupPriority() {
        let flags = [false, true]
        for access in [AccessibilityTrust.Grant.none, .someApps, .allApps] {
            for active in flags {
                for microphone in flags {
                    for ready in flags {
                        var reads = 0
                        func availability() -> Bool { reads += 1; return ready }
                        let gap = SetupGap.first(accessibility: access, engineActive: active,
                                                 microphoneAuthorized: microphone, hasAPIKey: availability())
                        let expected: SetupGap? = access == .none ? .accessibility
                            : !microphone ? .microphone : !ready ? .apiKey : !active ? .keyInactive : access == .someApps ? .accessibilitySomeApps : nil
                        XCTAssertEqual(gap, expected)
                        XCTAssertEqual(reads, access != .none && microphone ? 1 : 0)
                    }
                }
            }
        }
        for (state, _) in SharedVectorSessionTests.states {
            for gap in [nil, SetupGap.accessibility, .accessibilitySomeApps, .keyInactive, .microphone, .apiKey] {
                for failure in [nil, DictationFailure.auth, .modelAccess, .timeout] {
                    let status = MenuBarStatus.derive(state: state, gap: gap, keyProblem: failure, keyName: "probe")
                    let diagnosis = failure == .auth || failure == .modelAccess
                    let attention = (gap != nil && gap != .accessibilitySomeApps) || diagnosis
                    let icon: MenuBarStatus.Icon = switch state {
                    case .warming, .recording: .listening
                    case .finalizing, .transcribing, .inserting: .processing
                    default: attention ? .attention : .idle
                    }
                    XCTAssertEqual(status.icon, icon)
                    XCTAssertEqual(status.canStop, icon == .listening)
                    XCTAssertEqual(status.gap, gap)
                    XCTAssertFalse(status.line.isEmpty)
                    if state.isAtRest, let gap, gap != .accessibilitySomeApps || !diagnosis {
                        XCTAssertEqual(status.line, gap.message)
                    }
                }
            }
        }
    }

    func testDeliveryMessagesMatchTheDestination() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipIf(env["JOT_VERIFY"] != "1", "Run scripts/verify.sh for clipboard refusal")
        let outcomes = try XCTUnwrap(env["JOT_PILL_CASES"]).split(separator: "\n")
        XCTAssertTrue(outcomes.contains("board|false|false|false|0|1"))
        XCTAssertTrue(outcomes.contains("board|false|true|false|0|1"))
        XCTAssertTrue(outcomes.contains("board|true|false|true|1|1"))
        XCTAssertTrue(outcomes.contains("board|true|true|true|1|1"))
        XCTAssertTrue(outcomes.contains { $0.hasPrefix("copied|success|Copied") })
        XCTAssertTrue(outcomes.contains("inserted|success|success"))
        for refuse in [false, true] {
            for route in Route.allCases {
                try await replay(route, refuse)
            }
        }
    }

    private func replay(_ route: Route, _ refuse: Bool) async throws {
        let board = RefusingBoard(refusal: refuse)
        var delivered: String?
        var posted = 0
        let paster = PasteInserter(pasteboard: board, restoreDelay: 0.02, waitsForRead: { route == .promised }) {
            if route == .refusedKey { return false }
            posted += 1
            board.board.appReadsText()
            delivered = board.board.string
            return true
        }
        let inserter = InsertionCoordinator(
            paster: paster, axInsert: { text, _ in
                if route == .direct { delivered = text; return .landed }
                return route == .secure ? .secureField : .notPossible
            }, isSecureInputActive: { false }, frontmostApp: { DictationContext(targetPID: 41) },
            canPostKeystrokes: { route != .copy }
        )
        let mic = DictationCoordinatorTests.FakeCapture()
        let c = DictationCoordinator(
            audioFactory: { mic }, transcription: DictationCoordinatorTests.FakeTranscription(),
            insertion: inserter, contextProvider: { DictationContext(targetPID: 41) },
            noiseHandlingEnabled: { false }, currentProvider: { .gemini }, secureInputActive: { false }
        )
        let db = try XCTUnwrap(store)
        c.onSessionUpdate = { db.upsert(meta: $0, folder: $1) }
        XCTAssertTrue(c.handle(.begin))
        let deadline = Date().addingTimeInterval(4)
        while !mic.started && Date() < deadline { await Task.yield() }
        XCTAssertTrue(mic.started)
        let folder = try XCTUnwrap(c.activeSessionFolder)
        try Data(repeating: 1, count: 32_000).write(to: FileLayout.audioCAF(in: folder))
        c.handle(.finalize)
        while !c.state.isTerminal && Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
        let meta = try XCTUnwrap(SessionMeta.read(from: folder))
        let text = board.board.string
        paster.restoreNow()
        db.reindex()
        let row = try XCTUnwrap(db.records().first)
        XCTAssertEqual(row.displayText, "clean")
        XCTAssertEqual(c.lastResult, "clean")
        XCTAssertEqual(row.status, meta.status.rawValue)
        let trace = "route=\(route), refused=\(refuse), outcome=\(row.status), writes=\(board.writes), posted=\(posted), board=\(text ?? "empty")"
        switch c.state {
        case .done(.inserted):
            XCTAssertEqual(row.status, "inserted")
            XCTAssertEqual(delivered, "clean", trace)
        case .done(.copiedToClipboard):
            XCTAssertEqual(row.status, "copiedToClipboard")
            XCTAssertEqual(text, "clean", trace)
        case .done(.awaitingChip):
            XCTAssertTrue(refuse)
            XCTAssertEqual(row.status, "awaitingChip")
            XCTAssertEqual(posted, 0)
            XCTAssertNil(delivered)
        case .done(.heldForSecureField):
            XCTAssertEqual(route, .secure)
            XCTAssertEqual(text, "before")
            XCTAssertEqual(board.writes, 0)
            XCTAssertNil(delivered)
        default: XCTFail(trace)
        }
        if !refuse {
            switch route {
            case .copy, .refusedKey: XCTAssertEqual(c.state, .done(.copiedToClipboard))
            case .direct, .fixedDelay, .promised: XCTAssertEqual(c.state, .done(.inserted))
            case .secure: XCTAssertEqual(c.state, .done(.heldForSecureField))
            }
        }
        XCTAssertTrue(db.deleteAll(removeFolders: true))
    }
}
