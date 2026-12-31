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
import Foundation
import Synchronization
@testable import JotCore

final class Destination: Sendable {
    let code: Int
    let response: Data
    let posts = Mutex<[Data]>([])
    init(_ code: Int, _ response: Data) { self.code = code; self.response = response }

    func post(_ url: URL, multipart: Multipart, deadline: TimeInterval, label: String,
              isAuthorized: @escaping @Sendable () -> Bool = { true },
              modelGuidance: String? = nil,
              waitsOnce: (Int, Data) -> Bool = { _, _ in false },
              error: (Int, Data) -> TranscriptionError) async throws -> Data {
        precondition(url.scheme == "https" && deadline > 0 && !label.isEmpty)
        precondition(isAuthorized())
        posts.withLock { $0.append(multipart.finished()) }
        if code != 200 { throw error(code, response) }
        return response
    }
}

/// Each script row is one response. Engine-level retries are exercised
/// separately by OpenRouter's URLProtocol tests.
struct BufferedOpenRouter: TranscriptionEngine {
    let http: Destination
    let modelID = OpenRouter.defaultModel

    func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        let upload = try OpenRouterUpload(cafURL: cafURL, model: modelID)
        let form = upload.form(keywords: keywords, languages: .automatic)
        let data = try await http.post(OpenRouterUpload.url, multipart: form, deadline: deadline, label: modelID,
                                       error: { OpenRouter.httpError(status: $0, data: $1, model: modelID) })
        return try OpenRouter.extractText(from: data)
    }
}

/* engines */

@main enum Requests {
    static func audio(_ file: URL, frames: Int) throws {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                         channels: 1, interleaved: true),
              let data = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let samples = data.int16ChannelData?[0] else { throw CocoaError(.fileWriteUnknown) }
        let audio = try AVAudioFile(forWriting: file, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        data.frameLength = data.frameCapacity
        for i in 0..<frames { samples[i] = i % 80 < 40 ? 6000 : -6000 }
        try audio.write(from: data)
    }

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        var failures = [String](), count = 0
        for size in [8000, 16000] { try audio(root.appendingPathComponent("\(size).caf"), frames: size) }
        while let line = readLine() {
            let fields = line.split(separator: " ").map(String.init)
            let file = root.appendingPathComponent(fields[2] + ".caf")
            guard let code = Int(fields[3]), let payload = Data(base64Encoded: fields[4]),
                  let expected = Data(base64Encoded: fields[6] == "-" ? "" : fields[6]) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let target = Destination(code, payload)
            let engine: any TranscriptionEngine = switch fields[0] {
            case "microsoft": BufferedMicrosoft(http: target)
            case "elevenLabs": BufferedElevenLabs(http: target)
            case "openAI": BufferedOpenAI(http: target)
            case "openRouter": BufferedOpenRouter(http: target)
            case "xai": BufferedGrok(http: target)
            case "meta": BufferedMeta(client: BufferedMetaClient(http: target))
            default: preconditionFailure("unscripted provider")
            }
            var value = "", kind = "ok"
            do { value = try await engine.transcribe(cafURL: file, keywords: [], deadline: 30) }
            catch let error as TranscriptionError { kind = error.errorCode }
            let bodies = target.posts.withLock { $0 }
            let wav = fields[0] == "meta"
            let marker = wav ? "RIFF" : "fLaC"
            let part = ["meta", "microsoft"].contains(fields[0]) ? "audio" : "file"
            let format = wav ? "wav" : "flac"
            let header = "name=\"\(part)\"; filename=\"audio.\(format)\"\r\nContent-Type: audio/\(format)\r\n\r\n\(marker)"
            guard bodies.count == 1, let body = bodies.first, body.range(of: Data(header.utf8)) != nil else {
                throw CocoaError(.fileReadUnknown)
            }
            if kind != fields[5] || !value.utf8.elementsEqual(expected) { failures.append(fields[1]) }
            count += 1
        }
        precondition(count == 134)
        let groups = Dictionary(grouping: failures, by: { $0 }).map { "\($0.key)=\($0.value.count)" }.sorted()
        print("\(failures.isEmpty ? "PASS" : "FAIL") Mac request builders: \(count) forms, \(failures.count) response mismatches \(groups)")
        if !failures.isEmpty { exit(1) }
    }
}
