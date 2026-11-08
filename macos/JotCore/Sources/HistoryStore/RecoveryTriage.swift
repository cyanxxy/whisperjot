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

/// What to do with a dictation whose process died mid-flight — the pure core of
/// `RecoveryScanner`, extracted so both platforms can be pinned to the same
/// answers by `shared/vectors/recovery.json`.
///
/// The whole contract used to be prose-matched between Swift and C#, and it had
/// already drifted: the ordering rule below is first in the Swift and was
/// asserted only in the C# tests. These rules decide whether a user's words
/// come back, so they are the last place to leave a handshake agreement.
public enum RecoveryTriage {
    public enum Disposition: String, Equatable, Sendable, Codable {
        /// A transcript was already stored: surface it, upload nothing.
        case surfaceStoredTranscript
        /// Nothing to work from — write a terminal status rather than queue it.
        case failNoAudio
        /// The most recent interruption, with audio: transcribe it once.
        case autoTranscribe
        /// An older interruption with audio: visible and retryable, but never
        /// uploaded unasked.
        case manualRetry
    }

    /// The order of these checks IS the rule.
    ///
    /// The transcript check MUST come first. Under "Never keep audio" the CAF
    /// is already purged by the time recovery runs, so checking audio first
    /// turned a session whose words were safely stored into a dead-end
    /// `no_audio_file` failure — the words were right there and the user was
    /// told the recording was gone.
    public static func decide(hasTranscript: Bool, hasAudio: Bool, isMostRecent: Bool) -> Disposition {
        if hasTranscript { return .surfaceStoredTranscript }
        guard hasAudio else { return .failNoAudio }
        // Only the most recent is transcribed automatically: a crash with ten
        // queued dictations must not spend ten uploads of the user's quota
        // behind their back.
        return isMostRecent ? .autoTranscribe : .manualRetry
    }

    /// The code and message an older interruption is left with.
    ///
    /// `"recovered"` is always set, because a row that kept its previous code
    /// (`engine_died`, say) would be picked up by the next automatic drain and
    /// uploaded on its own. The previous code moves to the message so the
    /// reason it was interrupted is not lost — but only when nothing more
    /// specific is already there.
    public static func manualRetryLabels(
        previousCode: String?, existingMessage: String?
    ) -> (code: String, message: String?) {
        guard let previousCode, previousCode != recoveredCode, existingMessage == nil else {
            return (recoveredCode, existingMessage)
        }
        return (recoveredCode, previousCode)
    }

    public static let recoveredCode = "recovered"
    public static let noAudioCode = "no_audio_file"
}
