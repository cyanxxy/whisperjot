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

/// What the server said. Deliberately small: everything the Live API sends that
/// Jot does not act on becomes `nil` rather than a case, so an API that grows new
/// message types does not start throwing in the middle of someone's dictation.
public enum LiveEvent: Equatable, Sendable {
    /// The credential was accepted and the session is configured. Audio sent
    /// before this arrives is buffered, not lost.
    case setupComplete
    /// A speculative hypothesis, replaced by later ones. **Display only.**
    /// Shown after any accumulated `.partialDelta` prefix. This must never
    /// reach the cursor, History, or `rawTranscript`.
    case partial(String)
    /// An incremental display fragment appended to the live preview (for
    /// dialects like Azure Realtime that stream deltas piece by piece).
    /// Replaces any prior speculative `.partial` tail. **Display only.**
    case partialDelta(String)
    /// Authoritative text: in VERBATIM mode one finished segment, in SMART mode
    /// the whole cleaned transcript so far (each replaces the last, which the
    /// dialect's `joinFinals` owns). A turn may carry several of these, so one
    /// arriving says nothing about whether more are coming — that is what
    /// `turnComplete` is for.
    case final(String)
    /// The server has finished the turn: every final for the audio in front of
    /// `activityEnd` has been sent. Until this arrives, the finals in hand may be
    /// only a prefix of the transcript, and a prefix reads exactly like a whole.
    case turnComplete
    /// The server is closing the session — the 10-minute cap, or its own reasons.
    case goAway
    /// An error envelope. Terminal for the session.
    case failed(String)
}

/// Everything that varies per session.
public struct LiveSetup: Equatable, Sendable {
    /// Stable since 2026-12-10 and the named successor to
    /// gemini-3.5-transcribe-live; aistudio.google.com/docs/models/gemini-transcribe-live-1
    /// (checked 2026-12-14) says the Live API setup schema is unchanged.
    public static let defaultModel = "gemini-transcribe-live-1"

    public var model: String
    public var smart: Bool
    public var customVocabulary: [String]

    public init(model: String = LiveSetup.defaultModel,
                smart: Bool = true,
                customVocabulary: [String] = []) {
        self.model = model
        self.smart = smart
        self.customVocabulary = customVocabulary
    }
}

/// Frame construction and decoding for the Live API WebSocket, as pure functions
/// over `Data` so every one of them is testable without a socket.
public enum LiveProtocol {

    public static let audioMIME = "audio/pcm;rate=16000"

    /// The ONLY place a live setup frame is constructed.
    ///
    /// **NEVER add `languageCodes` here without probing it first.** On the
    /// interactions endpoint, sending `language_codes` alongside `mode: smart`
    /// returns VERBATIM output with HTTP 200, no error, and no runtime signal of
    /// any kind — the formatting silently stops happening and nothing anywhere
    /// says so. The live API takes both fields in the same object, and the
    /// published example pairs them, which is precisely how that bug would ship
    /// a second time. Omitting the field is also what the docs prescribe for
    /// automatic language detection, so there is no cost to leaving it out.
    ///
    /// Manual VAD is not optional here: Jot decides turn boundaries from the
    /// hotkey, so server-side voice detection would cut turns in the middle of
    /// someone pausing to think.
    public static func setupFrame(_ setup: LiveSetup) -> Data {
        var transcription: [String: Any] = ["mode": setup.smart ? "SMART" : "VERBATIM"]
        if !setup.customVocabulary.isEmpty {
            transcription["customVocabulary"] = setup.customVocabulary
        }
        let frame: [String: Any] = [
            "setup": [
                "model": "models/\(setup.model)",
                "generationConfig": ["responseModalities": ["TEXT"]],
                "inputAudioTranscription": transcription,
                "realtimeInputConfig": [
                    "automaticActivityDetection": ["disabled": true],
                ],
            ],
        ]
        return (try? JSONSerialization.data(withJSONObject: frame)) ?? Data()
    }

    public static func audioFrame(_ pcm: Data) -> Data {
        let frame: [String: Any] = [
            "realtimeInput": [
                "audio": ["data": pcm.base64EncodedString(), "mimeType": audioMIME],
            ],
        ]
        return (try? JSONSerialization.data(withJSONObject: frame)) ?? Data()
    }

    public static func activityStartFrame() -> Data {
        (try? JSONSerialization.data(withJSONObject: ["realtimeInput": ["activityStart": [:] as [String: Any]]])) ?? Data()
    }

    public static func activityEndFrame() -> Data {
        (try? JSONSerialization.data(withJSONObject: ["realtimeInput": ["activityEnd": [:] as [String: Any]]])) ?? Data()
    }

    /// Decodes one server frame into everything it says, in the order it must be
    /// acted on.
    ///
    /// Returns an empty array for anything unrecognised. That is deliberate: an
    /// unknown message is not a reason to tear down a session that is otherwise
    /// transcribing someone's sentence, and the fallback to the batch path is
    /// reserved for failures that actually cost words.
    ///
    /// A frame is a bag of fields, not one message, so this returns all of them.
    /// Returning the first match is how a frame carrying both an interim and a
    /// final lost the final: the interim went to the HUD and the authoritative
    /// text went nowhere. The order is final, then interim, then end of turn,
    /// then goAway — the final must be in hand before the turn is declared over,
    /// and the interim is only ever display. The two never mix: they come from
    /// different keys, and reading an interim as final is the one mistake in
    /// this file that puts speculative text on the user's cursor.
    ///
    /// `smart`: a SMART final whose `text` is unset is the document after a
    /// voice edit cleared it ("If a voice edit clears all text, `text` is unset
    /// (treat as \"\")", live-transcribe guide, read 2026-12-04), so it is a
    /// final of "", not nothing.
    public static func decode(_ data: Data, smart: Bool = false) -> [LiveEvent] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return []
        }
        if root["setupComplete"] != nil || root["setup_complete"] != nil {
            return [.setupComplete]
        }
        if let error = root["error"] as? [String: Any] {
            let message = error["message"] as? String ?? "unknown live error"
            return [.failed(message)]
        }
        var events: [LiveEvent] = []
        var goAway = root["goAway"] != nil || root["go_away"] != nil
        if let content = (root["serverContent"] ?? root["server_content"]) as? [String: Any] {
            if let text = transcriptText(content, "inputTranscription", "input_transcription") {
                events.append(.final(text))
            } else if smart, (content["inputTranscription"] ?? content["input_transcription"]) is [String: Any] {
                events.append(.final(""))
            }
            if let text = transcriptText(content, "interimInputTranscription", "interim_input_transcription") {
                events.append(.partial(text))
            }
            // Either flag ends the turn. The Live API documents both as "the
            // model is done", and which one a transcription-only model sends is
            // not something any recorded frame pins down.
            if flag(content, "turnComplete", "turn_complete")
                || flag(content, "generationComplete", "generation_complete") {
                events.append(.turnComplete)
            }
            if content["goAway"] != nil || content["go_away"] != nil { goAway = true }
        }
        // Last, so whatever the same frame delivered is recorded first.
        if goAway { events.append(.goAway) }
        return events
    }

    /// Joins a turn's finals into one transcript.
    ///
    /// No recorded frame pins down their shape: they may be whole segments
    /// ("Ship it." / "Then go.") or incremental fragments that carry their own
    /// leading space (" Ship", " it"). Both must come out as ordinary prose, so a
    /// space is added at a boundary only when neither side already has one and
    /// the next piece does not open with punctuation that belongs to the word
    /// before it. Whitespace inside a piece — SMART mode's own line breaks — is
    /// left exactly as the model wrote it.
    static func joinFinals(_ finals: [String]) -> String {
        var joined = ""
        for piece in finals where !piece.isEmpty {
            if let last = joined.last, let first = piece.first,
               !last.isWhitespace, !first.isWhitespace, !attachesLeft(first) {
                joined += " "
            }
            joined += piece
        }
        return joined.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func attachesLeft(_ c: Character) -> Bool {
        ".,!?;:)]}…%".contains(c)
    }

    private static func flag(_ content: [String: Any], _ camel: String, _ snake: String) -> Bool {
        ((content[camel] ?? content[snake]) as? Bool) == true
    }

    /// Accepts both camelCase and snake_case because the two documented clients
    /// disagree about which the socket speaks, and guessing wrong here would look
    /// exactly like a model that transcribes nothing.
    private static func transcriptText(_ content: [String: Any], _ camel: String, _ snake: String) -> String? {
        guard let node = (content[camel] ?? content[snake]) as? [String: Any],
              let text = node["text"] as? String,
              !text.isEmpty
        else { return nil }
        return text
    }
}
