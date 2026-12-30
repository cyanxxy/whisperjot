// Copyright 2026 Google LLC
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

/// One WebSocket message. Most services take JSON as text frames and some take
/// audio as raw binary; Gemini takes everything as binary JSON.
public enum LiveFrame: Equatable, Sendable {
    case text(String)
    case binary(Data)

    static func json(_ object: [String: Any]) -> LiveFrame {
        .text(String(decoding: (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data(), as: UTF8.self))
    }
}

/// Everything a streaming service does differently, and nothing else.
///
/// `LiveTranscriptionSession` owns the parts that keep words safe — the ring,
/// end-of-turn ordering behind the audio, the setup deadline, the byte count
/// the caller reconciles — and asks the dialect only what goes on the wire and
/// what came back. A dialect is therefore pure: frames in, events out, so each
/// one is pinned by tests without a socket.
public protocol LiveDialect: Sendable {
    /// Sent right after the socket opens: configuration, and for services that
    /// authenticate in-band, the credential.
    func openingFrames() -> [LiveFrame]
    /// Frames to answer a server frame with while still setting up — for a
    /// service that speaks first and is configured in reply.
    func handshakeReply(to data: Data) -> [LiveFrame]
    /// Sent once the session is set up, before the first audio.
    func turnStartFrames() -> [LiveFrame]
    /// One chunk of 16 kHz mono PCM16 little-endian, as the service wants it.
    func audioFrame(_ pcm: Data) -> LiveFrame
    /// Sent once every chunk is on the wire: the user has stopped.
    func turnEndFrames() -> [LiveFrame]
    /// What a server frame means. Gemini can signal completion separately
    /// from the last input transcript, which the session allows time to arrive.
    func decode(_ data: Data) -> [LiveEvent]
    /// The finals of one turn, as one transcript.
    func joinFinals(_ finals: [String]) -> String
}

public extension LiveDialect {
    func openingFrames() -> [LiveFrame] { [] }
    func turnStartFrames() -> [LiveFrame] { [] }
    func joinFinals(_ finals: [String]) -> String { LiveProtocol.joinFinals(finals) }
    func handshakeReply(to data: Data) -> [LiveFrame] { [] }
}

/// Gemini live-transcribe WebSocket examples, 2026-12-25. JSON text frames.
public struct GeminiLiveDialect: LiveDialect {
    public let setup: LiveSetup

    public init(setup: LiveSetup) {
        self.setup = setup
    }

    public func openingFrames() -> [LiveFrame] { [.text(String(decoding: LiveProtocol.setupFrame(setup), as: UTF8.self))] }
    public func turnStartFrames() -> [LiveFrame] { [.text(String(decoding: LiveProtocol.activityStartFrame(), as: UTF8.self))] }
    public func audioFrame(_ pcm: Data) -> LiveFrame { .text(String(decoding: LiveProtocol.audioFrame(pcm), as: UTF8.self)) }
    public func turnEndFrames() -> [LiveFrame] { [.text(String(decoding: LiveProtocol.activityEndFrame(), as: UTF8.self))] }
    public func decode(_ data: Data) -> [LiveEvent] { LiveProtocol.decode(data, smart: setup.smart) }

    /// VERBATIM finals are one segment each and are joined. A SMART final is
    /// "the cumulative, cleaned, and formatted transcript for the session so
    /// far", and the guide says to "replace its active transcript buffer with
    /// each finalized input_transcription instead of appending, or earlier
    /// turns will be duplicated" (live-transcribe guide, read 2026-12-04). So
    /// in SMART mode the last final is the whole transcript.
    public func joinFinals(_ finals: [String]) -> String {
        guard setup.smart else { return LiveProtocol.joinFinals(finals) }
        return (finals.last ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
