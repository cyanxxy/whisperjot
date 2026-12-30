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
    /// Gemini is still processing the interaction, even if an earlier
    /// generation already signalled completion.
    case turnPending
    /// The server signalled completion. A Gemini input transcript may
    /// still be in flight independently of this signal.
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
    public var languageCodes: [String]

    public init(model: String = LiveSetup.defaultModel,
                smart: Bool = true,
                customVocabulary: [String] = [], languageCodes: [String] = []) {
        self.model = model
        self.smart = smart
        self.customVocabulary = customVocabulary
        self.languageCodes = languageCodes
    }

    // Keep locale hints verbatim-only to avoid the Smart regression seen
    // on batch. A setup retry must remove something that was on the wire.
    var languageHints: [String] {
        smart ? [] : SpokenLanguages.geminiLocales(languageCodes)
    }

    var withoutHints: LiveSetup? {
        guard !customVocabulary.isEmpty || !languageHints.isEmpty else { return nil }
        return LiveSetup(model: model, smart: smart)
    }
}

/// Frame construction and decoding for the Live API WebSocket, as pure functions
/// over `Data` so every one of them is testable without a socket.
public enum LiveProtocol {

    public static let audioMIME = "audio/pcm;rate=16000"

    /// The ONLY place a live setup frame is constructed.
    ///
    /// Gemini live-transcribe guide, 2026-12-30.
    /// Manual VAD is not optional here: Jot decides turn boundaries from the
    /// hotkey, so server-side voice detection would cut turns in the middle of
    /// someone pausing to think.
    public static func setupFrame(_ setup: LiveSetup) -> Data {
        var transcription: [String: Any] = ["mode": setup.smart ? "SMART" : "VERBATIM"]
        let tags = setup.languageHints
        if !tags.isEmpty { transcription["languageCodes"] = tags }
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
    /// Gemini live-transcribe voice editing and Live API reference, 2026-12-30.
    /// SMART treats an unset text field as a clear. A present field must
    /// be a string in either mode, or even an earlier final is unsafe.
    public static func decode(_ data: Data, smart: Bool = false) -> [LiveEvent] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return []
        }
        if root["error"] != nil {
            // A gateway can echo credentials or screen vocabulary in any field.
            return [.failed("Gemini refused the live request")]
        }
        var events: [LiveEvent] = []
        if root["setupComplete"] != nil || root["setup_complete"] != nil {
            events.append(.setupComplete)
        }
        var goAway = root["goAway"] != nil || root["go_away"] != nil
        if let content = (root["serverContent"] ?? root["server_content"]) as? [String: Any] {
            if let input = content["inputTranscription"] ?? content["input_transcription"] {
                guard let node = input as? [String: Any], node["text"] == nil || node["text"] is String else {
                    return [.failed("Malformed Gemini live transcript")]
                }
                let text = node["text"] as? String ?? ""
                if smart || !text.isEmpty { events.append(.final(text)) }
            }
            if let interim = (content["interimInputTranscription"] ?? content["interim_input_transcription"]) as? [String: Any],
               let text = interim["text"] as? String, !text.isEmpty {
                events.append(.partial(text))
            }
            // BidiGenerateContentServerContent allows IN_PROGRESS alongside
            // turnComplete. Only IDLE establishes completion when status is
            // present. Older streams have just the generation or turn flag.
            if let status = content["interactionStatus"] ?? content["interaction_status"],
               status as? String != "IDLE" {
                events.append(.turnPending)
            } else if flag(content, "turnComplete", "turn_complete")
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
}
