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

// Run each detached build and main-actor publication as separate steps.
// No AVFoundation object, recording, dispatch queue or permission prompt.
@MainActor
private enum Harness {
    static var allowed = true
    static var work: [@MainActor () -> Void] = []
    static var replies: [@MainActor () -> Void] = []
    static var warms = false
    static var nextID = 0
    static var built: Int?
    static func schedule(_ task: @escaping @MainActor () -> Void) { work.append(task) }
    static func publish(_ task: @escaping @MainActor () -> Void) { replies.append(task) }
}

@MainActor
public final class AudioCaptureEngine {
    let id: Int
    init() {
        Harness.nextID += 1
        id = Harness.nextID
    }
    func prewarm() -> Bool {
        Harness.built = id
        return Harness.warms
    }
}

/* pool */

@main
private struct Replay {
    @MainActor
    static func check(_ trace: [UInt8]) -> String? {
        Harness.work = []
        Harness.replies = []
        Harness.nextID = 0
        Harness.allowed = true
        Harness.built = nil
        let pool = WarmEnginePool()
        var spare: Int?
        var warming = false
        var obsolete = false
        var candidate: Int?
        for event in trace {
            switch event {
            case 0:
                pool.prewarmNext()
                if Harness.allowed && spare == nil && !warming { warming = true }
            case 1:
                pool.refresh()
                spare = nil
                if warming { obsolete = true }
                else { warming = Harness.allowed }
            case 2:
                let next = Harness.nextID + 1
                let actual = pool.take().id
                if actual != spare ?? next { return "unexpected engine" }
                spare = nil
            case 3:
                Harness.allowed.toggle()
            case 4, 5:
                if Harness.work.isEmpty { continue }
                Harness.built = nil
                Harness.warms = event == 4
                let build = Harness.work.removeFirst()
                build()
                guard let id = Harness.built, Harness.replies.count == 1 else { return "build missing" }
                candidate = Harness.warms ? id : nil
            default:
                if Harness.replies.isEmpty { continue }
                let publish = Harness.replies.removeFirst()
                publish()
                spare = obsolete ? nil : candidate
                warming = obsolete && Harness.allowed
                obsolete = false
                candidate = nil
            }
            if Harness.work.count + Harness.replies.count != (warming ? 1 : 0) { return "pending count" }
        }
        let next = Harness.nextID + 1
        if pool.take().id != spare ?? next { return "final engine" }
        let empty = Harness.nextID + 1
        if pool.take().id != empty { return "engine reused" }
        return nil
    }

    @MainActor
    static func checkMicOwnership() {
        Harness.allowed = true
        Harness.warms = true
        let pool = WarmEnginePool()
        pool.prewarmNext()
        Harness.work.removeFirst()()
        pool.checkingMicrophone = true
        Harness.replies.removeFirst()()
        pool.refresh()
        pool.prewarmNext()
        precondition(Harness.work.isEmpty, "no warm-up during the mic check")
        pool.checkingMicrophone = false
        precondition(Harness.work.count == 1, "resume prewarming after the tap stops")
        Harness.work.removeFirst()()
        Harness.replies.removeFirst()()
        precondition(pool.take().id == Harness.built)
    }

    @MainActor
    static func main() {
        checkMicOwnership()
        let count = 823_543 // 7^7
        var trace = Array(repeating: UInt8(0), count: 7)
        for word in 0..<count {
            var code = word
            for index in trace.indices {
                trace[index] = UInt8(code % 7)
                code /= 7
            }
            if let error = check(trace) {
                print("FAIL warm graph: \(error) \(trace)")
                return
            }
        }
        print("PASS warm graph: \(count) seven-event schedules")
    }
}
