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

/// Saving a key and its Azure resource, with the check held open.
@MainActor
final class CredentialSaveTests: XCTestCase {
    typealias Outcome = CredentialSave.Outcome
    private struct Pair: Equatable { var resource: String, key: String? }

    @MainActor
    private final class World {
        var pair = Pair(resource: "old", key: "k-old")
        var provider: SettingsStore.TranscriptionProvider? = .microsoft
        var gemini = GeminiConfig()
        var version = UUID()
        var refusesKey = false
        /// The pair in force each time anyone was told of a change.
        var told: [Pair] = []
        var checked: [Pair] = []
        private var parked: [String: CheckedContinuation<GeminiClient.KeyCheck, Never>] = [:]
        private var tasks: [String: Task<Outcome, Never>] = [:]
        private var unwanted: Set<String> = []

        var vault: CredentialSave.Vault {
            .init(
                provider: { self.provider }, gemini: { self.gemini }, resource: { self.pair.resource },
                version: { _ in self.version }, savedKey: { _ in await self.pair.key },
                storeKey: { key, _ in
                    guard !self.refusesKey else { return false }
                    self.replaceKey(key)
                    return true
                },
                storeResource: { self.pair.resource = $0 },
                announceKey: { _ in self.told.append(self.pair) },
                announceResource: { self.told.append(self.pair) },
                validate: { _, key, resource, _ in await self.check(Pair(resource: resource, key: key)) },
                modelRefused: { _, _ in false }
            )
        }

        func replaceKey(_ key: String?) {
            pair.key = key
            version = UUID()
        }

        func removeKey() {
            KeychainStore.PendingSave.invalidate(.microsoft)
            replaceKey(nil)
        }

        private func check(_ pair: Pair) async -> GeminiClient.KeyCheck {
            checked.append(pair)
            return await withCheckedContinuation { parked["\(pair.resource)/\(pair.key ?? "")"] = $0 }
        }

        /// Starts a save and returns once its check is waiting, or it ended.
        func start(_ name: String, key: String?, resource: String,
                   provider: SettingsStore.TranscriptionProvider = .microsoft) async throws {
            let save = try XCTUnwrap(CredentialSave(.init(provider: provider, key: key, resource: resource), vault: vault))
            let before = checked.count
            var ended = false
            unwanted.remove(name) // an edit before Save is part of the draft
            tasks[name] = Task {
                let outcome = await save.run(isWanted: { !self.unwanted.contains(name) })
                ended = true
                return outcome
            }
            for _ in 0..<1000 where checked.count == before && !ended { await Task.yield() }
            XCTAssertTrue(checked.count > before || ended)
        }

        func edit(_ name: String) { unwanted.insert(name) }
        func cancel(_ name: String) { tasks[name]?.cancel() }

        func answer(_ name: String, _ check: GeminiClient.KeyCheck, key: String?, resource: String) async -> Outcome? {
            parked.removeValue(forKey: "\(resource)/\(key ?? "")")?.resume(returning: check)
            return await tasks[name]?.value
        }
    }

    private func save(
        _ world: World, key: String? = "k-new", resource: String = "new", answer: GeminiClient.KeyCheck,
        meanwhile: (World) -> Void = { _ in }
    ) async throws -> Outcome? {
        let checkedKey = key ?? world.pair.key
        try await world.start("a", key: key, resource: resource)
        XCTAssertEqual(world.told, [], "nothing is stored before the answer")
        meanwhile(world)
        return await world.answer("a", answer, key: checkedKey, resource: resource)
    }

    func testAPairIsStoredWholeAndAnnouncedOnce() async throws {
        for (answer, expected) in [(GeminiClient.KeyCheck.valid, Outcome.verified), (.unreachable, .unverified)] {
            let world = World()
            let outcome = try await save(world, answer: answer)
            XCTAssertEqual(outcome, expected)
            XCTAssertEqual(world.checked, [Pair(resource: "new", key: "k-new")])
            XCTAssertEqual(world.told, [Pair(resource: "new", key: "k-new")])
        }
    }

    func testARefusedOrUnstoredPairLeavesTheWorkingOne() async throws {
        let world = World()
        let working = world.pair
        let rejected = try await save(world, answer: .rejected("no"))
        XCTAssertEqual(rejected, .rejected("no"))
        world.refusesKey = true
        let unstored = try await save(world, answer: .valid)
        XCTAssertEqual(unstored, .notStored)
        XCTAssertEqual(world.pair, working)
        XCTAssertEqual(world.told, [])
    }

    func testAnyLaterChoiceOutranksTheCheck() async throws {
        let changes: [(String, (World) -> Void)] = [
            ("cancelled", { $0.cancel("a") }), ("draft edited or page closed", { $0.edit("a") }),
            ("service switched", { $0.provider = .openAI }), ("key replaced", { $0.replaceKey("k-other") }),
            ("key removed", { $0.removeKey() }), ("resource changed", { $0.pair.resource = "other" }),
        ]
        for (label, change) in changes {
            for key in ["k-new", nil] {
                for answer in [GeminiClient.KeyCheck.valid, .unreachable, .rejected(nil)] {
                    let world = World()
                    var chosen = world.pair
                    let outcome = try await save(world, key: key, answer: answer) {
                        change($0)
                        chosen = $0.pair
                    }
                    XCTAssertEqual(outcome, .superseded, label)
                    XCTAssertEqual(world.pair, chosen, label)
                    XCTAssertEqual(world.told, [], label)
                }
            }
        }
    }

    func testCorrectingOnlyTheResourceChecksItWithTheSavedKey() async throws {
        let world = World()
        let version = world.version
        let outcome = try await save(world, key: nil, answer: .valid)
        XCTAssertEqual(outcome, .verified)
        XCTAssertEqual(world.checked, [Pair(resource: "new", key: "k-old")])
        XCTAssertEqual(world.told, [Pair(resource: "new", key: "k-old")])
        XCTAssertEqual(world.version, version, "the key was not written again")

        let unreadable = World()
        unreadable.pair.key = nil
        let refused = try await save(unreadable, key: nil, answer: .valid)
        XCTAssertEqual(refused, .savedKeyUnreadable)
        XCTAssertEqual(unreadable.checked, [])
        XCTAssertEqual(unreadable.pair.resource, "old")
    }

    func testAGatewayChangedDuringAGeminiCheckKeepsTheKeyFromIt() async throws {
        let world = World()
        world.provider = .gemini
        try await world.start("a", key: "k-new", resource: "", provider: .gemini)
        world.gemini.endpoint = try XCTUnwrap(URL(string: "https://other.example"))
        let outcome = await world.answer("a", .valid, key: "k-new", resource: "")
        XCTAssertEqual(outcome, .superseded)
        XCTAssertEqual(world.pair.key, "k-old")
    }

    func testDraftsThatCannotBeSaved() {
        let saved = UserDefaults.standard.object(forKey: "microsoftResource")
        defer {
            UserDefaults.standard.set(saved, forKey: "microsoftResource")
            KeychainStore.resetMemory()
        }
        UserDefaults.standard.set("old", forKey: "microsoftResource")
        for hasKey in [false, true] {
            KeychainStore.recordPresence(hasKey, .microsoft)
            func canSave(_ key: String?, _ resource: String) -> Bool {
                CredentialSave.Draft(provider: .microsoft, key: key, resource: resource).canSave
            }
            XCTAssertTrue(canSave("k", "old"))
            XCTAssertTrue(canSave("k", "new"))
            XCTAssertFalse(canSave("k", "-invalid"))
            XCTAssertFalse(canSave(nil, " old "), "nothing changed")
            XCTAssertEqual(canSave(nil, "new"), hasKey)
        }
        XCTAssertFalse(CredentialSave.Draft(provider: .openAI, key: nil).canSave)
    }

    /// Two windows, every order of starting, answering and one other change.
    func testReplaysTheCheckedOverlappingSaves() async throws {
        for row in try SelectionCases.load().saves {
            let world = World()
            var outcomes = ["none", "none"]
            var checked: [Pair?] = [nil, nil]
            for event in row.events {
                let parts = event.split(separator: ":").map(String.init)
                let index = Int(parts[1]) ?? 0
                switch parts[0] {
                case "start":
                    let key = row.shapes[index] == 1 ? nil : "k\(index)"
                    let resource = row.shapes[index] == 2 ? world.pair.resource : "r\(index)"
                    checked[index] = Pair(resource: resource, key: key ?? world.pair.key)
                    try await world.start("\(index)", key: key, resource: resource)
                case "cancel": world.cancel("\(index)")
                case "edit": world.edit("\(index)")
                case "service": world.provider = .openAI
                case "replace": world.replaceKey("k2")
                case "remove": world.removeKey()
                case "resource": world.pair.resource = "r2"
                default:
                    let reply: GeminiClient.KeyCheck = switch parts[0] {
                    case "reject": .rejected(nil)
                    case "offline": .unreachable
                    default: .valid
                    }
                    world.refusesKey = parts[0] == "refuse"
                    let pair = try XCTUnwrap(checked[index])
                    let outcome = await world.answer("\(index)", reply, key: pair.key, resource: pair.resource)
                    world.refusesKey = false
                    outcomes[index] = switch outcome {
                    case .verified, .unverified, .modelRefused: "stored"
                    case .rejected: "rejected"
                    case .savedKeyUnreadable: "unreadable"
                    case .notStored: "refused"
                    case .superseded: "superseded"
                    case nil: "none"
                    }
                }
            }
            let names = ["r0", "r1", "r2", "old"], keys: [String?] = ["k0", "k1", "k2", "k-old", nil]
            XCTAssertEqual(world.pair, Pair(resource: names[row.pair[0]], key: keys[row.pair[1]]), "\(row)")
            XCTAssertEqual(world.told.count, row.commits, "\(row)")
            XCTAssertEqual(outcomes, row.outcomes, "\(row)")
        }
    }
}
