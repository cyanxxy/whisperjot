import Foundation
import Synchronization
import os

// transcribe.cpp 0.5.2, include/transcribe.h at af4ea6d, checked 2026-12-26.
// Integer session identities and scripted replies. No native loader or model.
let TRANSCRIBE_OK = 0, TRANSCRIBE_ERR_BACKEND = 8, TRANSCRIBE_ERR_ABORTED = 13
let TRANSCRIBE_ERR_OUTPUT_TRUNCATED = 18, TRANSCRIBE_ERR_OUTPUT_REPETITION = 19
let TRANSCRIBE_ERR_INPUT_TOO_SHORT = 21
let TRANSCRIBE_BACKEND_CPU = 1, TRANSCRIBE_BACKEND_METAL = 2
struct transcribe_model_load_params { var backend = 0 }
struct transcribe_session_params { var n_threads = -1 }
func transcribe_model_load_params_init(_ params: inout transcribe_model_load_params) { params = .init() }
func transcribe_session_params_init(_ params: inout transcribe_session_params) { params = .init() }

private func require(_ condition: @autoclosure () -> Bool, line: Int = #line) {
    if !condition() {
        print("FAIL Mac runtime assertion at Device.swift line \(line)")
        exit(1)
    }
}

enum TranscribeNative { static func statusText(_ status: Int) -> String { "status \(status)" } }
enum GGUFEngine { static let minimumTermLength = 2 }
enum ParakeetVocabulary {
    static func usableTerms(from list: [String], minimumLength: Int) -> [String] { list }
}
enum GGUFCatalog {
    struct Artifact: Sendable {
        let id: String
        var architecture: String { "test" }
        var displayName: String { id }
    }
    static func fileURL(_ item: Artifact) -> URL { URL(fileURLWithPath: "/" + item.id) }
}

struct Device {
    var metal = true
    var live: Int?
    var next = 0
    var opens = [Int]()
    var closes = 0
    var model = ""
    var replies = [(Int, String)]()
    var last = "previous"
    var reads = 0
    var failLoad = false

    mutating func open(_ path: String, _ load: inout transcribe_model_load_params,
                       _ options: inout transcribe_session_params, _ handle: inout Int?) -> Int {
        require(live == nil)
        require(options.n_threads == (load.backend == TRANSCRIBE_BACKEND_CPU ? 0 : 1))
        if failLoad { return 1 }
        opens.append(load.backend)
        next += 1
        model = path
        live = next
        handle = next
        return TRANSCRIBE_OK
    }

    mutating func free(_ session: Int) {
        require(session == live)
        live = nil
        closes += 1
    }

    mutating func run(_ session: Int) -> Int {
        require(session == live)
        let (status, words) = replies.removeFirst()
        if [0, 13, 18, 19].contains(status) { last = words }
        return status
    }

    mutating func read(_ session: Int) -> String {
        require(session == live)
        reads += 1
        return last.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension GGUFRuntime {
    private func decode(_ name: String) async throws -> LongClip.Run {
        try await transcribe(samples: [0.25], artifact: .init(id: name), vocabulary: [], until: .now + .seconds(30))
    }

    func trace(_ actions: [Int]) async throws {
        var selected: String?
        var loads = 0
        for action in actions {
            if action < 4 {
                let name = action % 2 == 0 ? "A" : "B"
                if selected != name { loads += 1 }
                selected = name
                if action < 2 {
                    try prewarm(.init(id: name))
                } else {
                    device.replies = [(0, " fresh ")]
                    let result = try await decode(name)
                    require(result == LongClip.Run(text: "fresh", stoppedEarly: false))
                }
            } else if action == 4 {
                unload()
                selected = nil
            } else if action == 5 {
                unloadIfIdle(after: .zero)
                selected = nil
            } else {
                unloadIfIdle(after: .seconds(3600))
            }
            require(device.opens.count == loads)
            require(device.live == session && loadedID == selected)
            require(device.closes + (selected == nil ? 0 : 1) == loads)
            if let selected { require(device.model == "/" + selected) }
        }
        unload()
        require(device.closes == loads && device.live == nil)
    }

    func statuses() async throws {
        for status in 0...21 where status != TRANSCRIBE_ERR_BACKEND {
            for empty in [true, false] {
                device.replies = [(0, "earlier"), (status, empty ? "  " : " current ")]
                _ = try await decode("A")
                let old = device.reads
                let partial = [13, 18, 19].contains(status)
                do {
                    let result = try await decode("A")
                    require(status == 0 || status == 21 || (partial && !empty))
                    require(result.stoppedEarly == partial)
                    require(result.text == (empty || status == 21 ? "" : "current"))
                } catch Failure.run {
                    require(status != 0 && status != 21 && (!partial || empty))
                }
                require(device.reads - old == (status == 0 || partial ? 1 : 0))
            }
        }
        unload()
        device.failLoad = true
        do {
            try prewarm(.init(id: "B"))
            require(false)
        } catch Failure.load { require(device.live == nil && session == nil) }
        device.failLoad = false
        device.metal = false
        do {
            try prewarm(.init(id: "A"))
            require(false)
        } catch Failure.noMetal { require(device.live == nil && session == nil) }
    }

    func fallback() async throws -> [Int] {
        device.replies = [(8, "stale"), (0, "recovered"), (0, "second")]
        let a = try await decode("A")
        require(a.text == "recovered" && device.reads == 1)
        require(device.opens == [TRANSCRIBE_BACKEND_METAL, TRANSCRIBE_BACKEND_CPU])
        unload()
        let b = try await decode("B")
        require(b.text == "second" && device.reads == 2)
        unload()
        return device.opens
    }
}

@main
struct Driver {
    static func main() async throws {
        for mask in 0..<2401 {
            var code = mask
            var actions = [Int]()
            for _ in 0..<4 {
                actions.append(code % 7)
                code /= 7
            }
            try await GGUFRuntime().trace(actions)
        }
        print("PASS Mac runtime: 2,401 load, run and idle schedules")
        try await GGUFRuntime().statuses()
        print("PASS Mac runtime: 42 result/status combinations and two load failures")
        let devices = try await GGUFRuntime().fallback()
        print("Mac runtime: GPU failure, recovery, unrelated model backends", devices)
    }
}
