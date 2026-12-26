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

@preconcurrency import AVFoundation
import Observation
import SwiftUI
import Synchronization

enum AppIdentity {
    static var storageFolderName: String { preconditionFailure("missing isolated root") }
}
public struct SettingsStore {
    public init() {}
    public var audioRetentionDays: Int { 7 }
}

private enum Mailbox {
    typealias Callback = @MainActor @Sendable () -> Void
    static let jobs = Mutex<[Callback]>([])
    static func post(_ action: @escaping Callback) { jobs.withLock { $0.append(action) } }
    @MainActor static func run() {
        let callback = jobs.withLock { $0.removeFirst() }
        callback()
    }
    static var count: Int { jobs.withLock { $0.count } }
    @MainActor static func drain() { while count > 0 { run() } }
}

// AVAudioPlayer.init(contentsOf:), play() and AVAudioPlayerDelegate,
// Apple documentation reviewed 2026-12-26. No actual output is started.
@MainActor
private final class Device: NSObject {
    static var retain = true
    static var players: [Device] = []
    static weak var current: Device?
    static var mode: Character = "P"
    weak var delegate: AudioClipPlayer?
    let url: URL
    var playing = false

    init(contentsOf url: URL) throws {
        if Self.mode == "E" { throw CocoaError(.fileReadCorruptFile) }
        self.url = url
        super.init()
        if Self.retain { Self.players.append(self) }
    }
    func play() -> Bool {
        if Self.mode == "R" { return false }
        playing = true
        Self.current = self
        return true
    }
    func stop() { playing = false }
    func finish(_ event: Character) {
        precondition(playing && delegate != nil)
        playing = false
        if event == "X" { delegate?.audioPlayerDecodeErrorDidOccur(self, error: CocoaError(.fileReadCorruptFile)) }
        else { delegate?.audioPlayerDidFinishPlaying(self, successfully: event == "F") }
    }
}

@MainActor private enum Silent {
    static weak var current: AVAudioPlayer?
    static var completed = false
    static func accept(_ value: AVAudioPlayer) -> Bool {
        current = value
        return !value.isPlaying
    }
}

/* player */

@MainActor private enum Controls {
    static var action: (() -> Void)?
    static var label = ""
    static func capture(_ body: @escaping () -> Void) -> () -> Void { action = body; return body }
    static func title(_ text: String) -> String { label = text; return text }
}

private struct Sheet: View {
    let audioPlayer: AudioClipPlayer
    let record: (folderURL: URL, id: Int)
    var body: some View { audioButton }
    @ViewBuilder
    /* button */

    func render() -> String {
        Controls.action = nil
        Controls.label = ""
        let image = ImageRenderer(content: self).cgImage
        precondition(image != nil)
        switch Controls.label {
        case "Play Audio": return "play"
        case "Stop": return "stop"
        case "Audio removed by retention policy": return "removed"
        default: return "other"
        }
    }
}

@MainActor private final class Details {
    struct Item { let id: UUID }
    let folder: URL
    let record = Item(id: UUID())
    let storeRefused: Bool
    var deletionFailed = false
    var detailRecord: Item?
    private var store: Details { self }
    init(folder: URL, refused: Bool) {
        self.folder = folder
        storeRefused = refused
        detailRecord = record
    }
    func delete(id: UUID, removeFolder: Bool) -> Bool {
        precondition(removeFolder && record.id == id)
        return !storeRefused && Self.removeFolder(folder)
    }
    private func reload() {}
    /* removal */
    func deleteFromSheet() {
        /* delete action */
    }
}

@main @MainActor
private enum Playback {
    private static let frames = 16_000
    static func makeAudio(_ file: URL) throws {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
              let data = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let samples = data.int16ChannelData?[0] else { throw CocoaError(.fileWriteUnknown) }
        let audio = try AVAudioFile(forWriting: file, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        data.frameLength = data.frameCapacity
        samples.update(repeating: 0, count: frames)
        try audio.write(from: data)
    }

    static func row(_ source: URL, partial: Bool = false) throws -> URL {
        var meta = SessionMeta(id: UUID(), startedAt: Date().addingTimeInterval(-172_800), status: .inserted)
        meta.rawTranscript = "example"
        meta.errorCode = partial ? "partial" : nil
        let folder = try FileLayout.makeSessionFolder(id: meta.id)
        precondition(meta.write(to: folder))
        try FileManager.default.copyItem(at: source, to: FileLayout.audioCAF(in: folder))
        return folder
    }

    static func replay(_ line: String, folders: [Int: URL], source: URL) throws -> Bool {
        let fields = line.split(separator: " ")
        precondition(fields.count == 6)
        var selected = 0, files = 3
        let player = AudioClipPlayer()
        var sheet: Sheet?
        Device.players = []
        for event in fields[0] {
            switch event {
            case "A", "B":
                sheet?.switchRow()
                selected = event == "A" ? 1 : 2
                guard let folder = folders[selected] else { throw CocoaError(.fileReadUnknown) }
                sheet = Sheet(audioPlayer: player, record: (folder, selected))
            case "P", "R", "E", "S":
                Device.mode = event
                _ = sheet?.render()
                guard let action = Controls.action else { return false }
                action()
            case "C": sheet?.leave(); sheet = nil; selected = 0
            case "U": _ = sheet?.render()
            case "D": Mailbox.run()
            case "F", "X", "N": Device.current?.finish(event)
            case "W":
                guard let folder = folders[selected] else { throw CocoaError(.fileReadUnknown) }
                try FileManager.default.removeItem(at: FileLayout.audioCAF(in: folder))
                files &= ~selected
            default: preconditionFailure("unknown event")
            }
        }
        let status = sheet?.render() ?? "closed"
        let running = Device.players.filter(\.playing)
        let actual = !player.isPlaying ? "-" : running.isEmpty ? "pending" : "playing"
        let agrees = selected == Int(fields[1]) && files == Int(fields[2]) && actual == fields[3]
            && Mailbox.count == Int(fields[4]) && status == fields[5] && running.count == (actual == "playing" ? 1 : 0)
            && running.allSatisfy { $0.url.deletingLastPathComponent().path == folders[selected]?.path }
        player.stop()
        Mailbox.drain()
        Controls.action = nil
        for (index, folder) in folders where files & index == 0 {
            try FileManager.default.copyItem(at: source, to: FileLayout.audioCAF(in: folder))
        }
        return agrees
    }

    static func retainedAudio(_ source: URL) throws -> Int {
        var lost = 0, readable = 0
        let files = FileManager.default
        for days in [-1, 0, 1, 7] {
            for partial in [true, false] {
                for timing in ["before", "during", "after"] {
                    let folder = try row(source, partial: partial)
                    let file = FileLayout.audioCAF(in: folder)
                    let player = AudioClipPlayer()
                    let sheet = Sheet(audioPlayer: player, record: (folder, 1))
                    let reader = try AVAudioFile(forReading: file)
                    let device = try AVAudioPlayer(contentsOf: file)
                    precondition(!device.isPlaying && abs(device.duration - 1) < 0.001)
                    func sweep() {
                        RetentionPolicy(audioRetentionDays: days).purgeExpiredAudio(recordingsRoot: FileLayout.recordingsRoot)
                    }
                    Device.mode = "P"
                    if timing == "before" { sweep() }
                    if sheet.render() == "play" { Controls.action?() }
                    if timing == "during" { sweep() }
                    if timing == "after" {
                        Device.current?.finish("F")
                        Mailbox.drain()
                        sweep()
                    }
                    let remains = days == 0 || days == 7 || (partial && days == -1)
                    precondition(files.fileExists(atPath: file.path) == remains)
                    precondition(SessionMeta.read(from: folder)?.rawTranscript == "example")
                    let label = sheet.render()
                    if !remains {
                        guard let data = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: AVAudioFrameCount(frames))
                        else { throw CocoaError(.fileReadUnknown) }
                        try reader.read(into: data)
                        if data.frameLength == frames { readable += 1 }
                    }
                    if player.isPlaying && (label != "stop" || Controls.action == nil) { lost += 1 }
                    sheet.leave()
                    precondition(!player.isPlaying && !Device.players.contains(where: \.playing))
                    Controls.action = nil
                    try files.removeItem(at: folder)
                }
            }
        }
        print("Mac file controls: \(readable) open readers completed after removal")
        print("\(lost > 0 ? "FAIL" : "PASS") Mac playback: Stop unavailable during \(lost)/24 retention cases")
        return lost
    }

    static func failedStarts(_ source: URL) throws -> Int {
        let folder = try row(source)
        let url = FileLayout.audioCAF(in: folder)
        let player = AudioClipPlayer()
        let sheet = Sheet(audioPlayer: player, record: (folder, 1))
        var silent = 0
        for outcome: Character in ["E", "R", "X", "N", "F"] {
            Device.mode = outcome
            let before = sheet.render()
            precondition(before == "play")
            Controls.action?()
            if outcome != "E" && outcome != "R" {
                precondition(sheet.render() == "stop")
                Device.current?.finish(outcome)
                Mailbox.drain()
            }
            precondition(!player.isPlaying)
            let label = sheet.render()
            if outcome != "F" && label == before { silent += 1 }
        }
        try Data().write(to: url)
        let invalid = try? AVAudioPlayer(contentsOf: url)
        precondition(invalid == nil && sheet.render() == "play")
        let decoder = DecoderPlayer()
        decoder.play(url: url)
        precondition(!decoder.isPlaying)
        Controls.action = nil
        print("\(silent > 0 ? "FAIL" : "PASS") Mac playback: \(silent)/4 failures indistinguishable from normal completion")
        return silent
    }

    static func deletion(_ source: URL) throws {
        var tested = 0
        for refused in [false, true] {
            for state: Character in ["P", "F", "X", "N"] {
                for early in [false, true] {
                    let folder = try row(source)
                    let details = Details(folder: folder, refused: refused)
                    let player = AudioClipPlayer()
                    let sheet = Sheet(audioPlayer: player, record: (folder, 1))
                    Device.mode = "P"
                    precondition(sheet.render() == "play")
                    Controls.action?()
                    if state != "P" { Device.current?.finish(state) }
                    if early { Mailbox.drain() }
                    details.deleteFromSheet()
                    precondition(details.deletionFailed == refused)
                    precondition(details.detailRecord == nil)
                    sheet.leave()
                    Mailbox.drain()
                    precondition(!player.isPlaying && !Device.players.contains(where: \.playing))
                    precondition(FileManager.default.fileExists(atPath: folder.path) == refused)
                    if refused { try FileManager.default.removeItem(at: folder) }
                    Controls.action = nil
                    tested += 1
                }
            }
        }
        print("PASS Mac playback: \(tested) delete and dismissal schedules")
    }

    // ObjectIdentifier compares live objects. Check a delayed callback
    // across a complete release and a fresh allocation without retaining
    // or dereferencing the previous player.
    static func delayed(_ source: URL) -> Int {
        Device.players = []
        Device.retain = false
        Device.mode = "P"
        var reused = 0, lost = 0
        for event: Character in ["F", "X", "N"] {
            for _ in 0..<256 {
                let player = AudioClipPlayer()
                player.play(url: source)
                let prior = Device.current.map(ObjectIdentifier.init)
                Device.current?.finish(event)
                player.stop()
                precondition(Device.current == nil)
                player.play(url: source)
                precondition(player.isPlaying)
                if Device.current.map(ObjectIdentifier.init) == prior { reused += 1 }
                Mailbox.drain()
                if !player.isPlaying { lost += 1 }
                player.stop()
            }
        }
        print("Player identity reuse observations: \(reused)/768, state lost \(lost)")
        return lost
    }

    static func decoderCallbacks(_ source: URL, keepAlive: Bool) async -> Int {
        var reused = 0, lost = 0
        for _ in 0..<128 {
            let player = DecoderPlayer()
            Silent.completed = false
            let (prior, held): (ObjectIdentifier, AVAudioPlayer?) = autoreleasepool {
                player.play(url: source)
                guard let device = Silent.current else { preconditionFailure("decoder unavailable") }
                let id = ObjectIdentifier(device)
                player.audioPlayerDidFinishPlaying(device, successfully: true)
                player.stop()
                return (id, keepAlive ? device : nil)
            }
            autoreleasepool {
                player.play(url: source)
                precondition(player.isPlaying && Silent.current?.isPlaying == false)
                if Silent.current.map(ObjectIdentifier.init) == prior { reused += 1 }
            }
            while !Silent.completed { await Task.yield() }
            if !player.isPlaying { lost += 1 }
            withExtendedLifetime(held) {}
            player.stop()
        }
        print("Silent AVAudioPlayer retained=\(keepAlive): reuse \(reused)/128, state lost \(lost)")
        if keepAlive && lost > 0 { print("FAIL Mac playback: overlapping decoder lifetimes lost current state") }
        return lost
    }

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        FileLayout.overrideRoot = root
        let source = root.appendingPathComponent("source.caf")
        try makeAudio(source)
        let folders = [1: try row(source), 2: try row(source)]
        var tested = 0, failed = 0
        while let line = readLine() {
            if try !autoreleasepool(invoking: { try replay(line, folders: folders, source: source) }) {
                failed += 1
                if failed == 1 { print("First mismatch: \(line)") }
            }
            tested += 1
        }
        print("\(failed == 0 ? "PASS" : "FAIL") Mac playback: \(tested) transitions, \(failed) mismatches")
        failed += try retainedAudio(source)
        failed += try failedStarts(source)
        try deletion(source)
        let delayedLoss = delayed(source)
        let nativeLoss = await decoderCallbacks(source, keepAlive: false)
        failed += await decoderCallbacks(source, keepAlive: true)
        if delayedLoss + nativeLoss > 0 {
            print("FAIL Mac playback: an earlier callback cleared a later player after identity reuse")
            failed += 1
        }
        if failed > 0 || tested == 0 { exit(1) }
    }
}
