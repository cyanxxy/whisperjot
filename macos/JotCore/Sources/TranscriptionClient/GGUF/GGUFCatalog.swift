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

/// The GGUF models Jot offers, each pinned to an exact file.
///
/// These complement Parakeet rather than replacing it: Parakeet on the Neural
/// Engine is the right default for the languages it covers, and everything
/// here is a language or a trade-off it does not. One file per model, which is
/// what makes this catalog stricter than the Core ML one — a GGUF model is a
/// single file whose publisher states its SHA-256, so a download can be
/// verified against a digest *we knew in advance* instead of trusted on first
/// use (`LocalModelReceipt` explains why the Core ML side cannot).
///
/// The pins (repository, revision, byte count, SHA-256) are transcribed from
/// Hex's own catalog — `anomalyco/hex`, `src/transcription/artifacts.rs` at
/// `fca10828`, read 2026-11-08, MIT — because they are already published,
/// reproducible conversions with recorded provenance, and re-deriving them
/// would add nothing. They are not verified by us until a download runs: if a
/// digest here is wrong, `install` refuses the file and nothing loads, which
/// is the failure we want rather than a model running unchecked.
public enum GGUFCatalog {

    public struct Artifact: Equatable, Sendable {
        /// Jot's stable identifier. Saved in settings and History, so it never
        /// changes once shipped.
        public var id: String
        public var displayName: String
        /// What this model is for, in the user's terms.
        public var summary: String
        public var repository: String
        /// An immutable commit, never a branch: a moving reference would mean
        /// a different file tomorrow.
        public var revision: String
        public var filename: String
        public var bytes: Int64
        public var sha256: String
        /// `general.architecture` as the file carries it, checked against the
        /// header before anything loads.
        public var architecture: String
        public var languages: [String]
        /// The licence the weights carry, for the credit Settings shows.
        public var licence: String

        public var downloadURL: URL? {
            URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(filename)")
        }

        /// Human-readable size, for a button that is about to cost someone a
        /// gigabyte of their connection.
        public var downloadSize: String {
            let formatter = ByteCountFormatter()
            formatter.allowedUnits = [.useMB, .useGB]
            formatter.countStyle = .file
            return formatter.string(fromByteCount: bytes)
        }
    }

    /// Everything on offer, in the order Settings lists it: broadest coverage
    /// first, then the single-language models.
    public static let all: [Artifact] = [
        Artifact(
            id: "whisper_large_v3_turbo",
            displayName: "Whisper Large v3 Turbo",
            summary: "99 languages · the broadest coverage here",
            repository: "handy-computer/whisper-large-v3-turbo-gguf",
            revision: "d222c9f621c1128299248f2ded4d8a1820519780",
            filename: "whisper-large-v3-turbo-Q8_0.gguf",
            bytes: 886_381_824,
            sha256: "d5e65f2b0828802ae2c231673d31982cebe3a778c95d9494a9f3efee6bd17448",
            architecture: "whisper",
            languages: [],
            licence: "MIT"
        ),
        Artifact(
            id: "qwen3_asr_06b",
            displayName: "Qwen3-ASR 0.6B",
            summary: "30 languages · Arabic, Japanese, Korean, Thai, Vietnamese",
            repository: "handy-computer/Qwen3-ASR-0.6B-gguf",
            revision: "e4e16599b900eb0cb36e524514756bb92eb092b7",
            filename: "Qwen3-ASR-0.6B-Q8_0.gguf",
            bytes: 850_423_456,
            sha256: "f081b2d5e23bd669d92cc331d722a8a0681943b8e6f34b48996fd5c319b5acd8",
            architecture: "qwen3_asr",
            languages: [
                "zh", "en", "yue", "ar", "de", "fr", "es", "pt", "id", "it", "ko", "ru", "th",
                "vi", "ja", "tr", "hi", "ms", "nl", "sv", "da", "fi", "pl", "cs", "fil", "fa",
                "el", "ro", "hu", "mk",
            ],
            licence: "Apache-2.0"
        ),
        Artifact(
            id: "sensevoice_small",
            displayName: "SenseVoice Small",
            summary: "Chinese, Cantonese, English, Japanese, Korean · the lightest model here",
            repository: "handy-computer/SenseVoiceSmall-gguf",
            revision: "4a08b8e900b38a977e32eb08d5d0697d6e72ba04",
            filename: "SenseVoiceSmall-Q8_0.gguf",
            bytes: 252_684_608,
            sha256: "6c759ee4c9748c9b3f7a5a60ca74f0f7e685fb9d45d1378fce7cfd62f59adf29",
            architecture: "sensevoice",
            languages: ["zh", "yue", "en", "ja", "ko"],
            licence: "MIT"
        ),
        Artifact(
            id: "granite_speech_5",
            displayName: "Granite Speech 5.0",
            summary: "7 languages · cased and punctuated",
            repository: "17slever17/granite-speech-5.0-470m-turboctc-multilingual-GGUF",
            revision: "62f64d9d5ad35989b06caf199cafe7155944a22b",
            filename: "granite-speech-5.0-470m-turboctc-multilingual-Q8_0.gguf",
            bytes: 505_663_136,
            sha256: "f3efdc05b85b3a764bb5bb7022e69f61cafcecc11605c881c6396a6ed07ec91b",
            architecture: "granite_speech5_ctc",
            languages: ["en", "fr", "de", "es", "pt", "it", "ja"],
            licence: "Apache-2.0"
        ),
        Artifact(
            id: "gigaam_v3",
            displayName: "GigaAM v3",
            summary: "Russian only · cased and punctuated",
            repository: "handy-computer/gigaam-v3-e2e-rnnt-gguf",
            revision: "3efd5b39882ceadca5570a8fb9fa1a2c801d6d6d",
            filename: "gigaam-v3-e2e-rnnt-Q8_0.gguf",
            bytes: 273_724_832,
            sha256: "78d63b47723b7f8d78c6113a6ef983b5a86e2a86f6c273e1f5cb6967b1c4467a",
            architecture: "gigaam",
            languages: ["ru"],
            licence: "MIT"
        ),
        Artifact(
            id: "nb_whisper_medium",
            displayName: "NB-Whisper Medium",
            summary: "Norwegian · the National Library of Norway's model",
            repository: "NbAiLab/nb-whisper-medium",
            revision: "0ed074d5985bd56ca4140159a9dbffbc3fb5117e",
            filename: "ggml-model-q5_0.bin",
            bytes: 539_212_484,
            sha256: "18733de634af639a43b0f8c5f5a2ea0920de4c5b32a5570ec130981581c0e5e7",
            architecture: "whisper",
            languages: ["no", "nb", "nn"],
            licence: "Apache-2.0"
        ),
        Artifact(
            id: "ivrit_whisper_large_v3_turbo",
            displayName: "ivrit.ai Whisper Large v3 Turbo",
            summary: "Hebrew · ivrit.ai's fine-tune",
            repository: "adolan/ivrit-whisper-large-v3-turbo-gguf",
            revision: "a12befaff80add995ac6a8fe10cbb7f38438c7b5",
            filename: "ivrit-whisper-large-v3-turbo-Q8_0.gguf",
            bytes: 886_381_536,
            sha256: "23756afa3d3c52cd3cb55e259c8373373eba6d19c3858a67531ba2772b7f272f",
            architecture: "whisper",
            languages: ["he"],
            licence: "Apache-2.0"
        ),
    ]

    public static func artifact(id: String) -> Artifact? {
        all.first { $0.id == id }
    }

    /// Models whose language list includes `code`, for recommending one.
    /// Whisper's empty list means "almost everything", so it is always a
    /// candidate.
    public static func recommended(for code: String) -> [Artifact] {
        all.filter { $0.languages.isEmpty || $0.languages.contains(code) }
    }

    // MARK: - Where models live

    /// Ours, not a dependency's: these files are downloaded, verified and
    /// deleted by Jot, so they live under Jot's own Application Support.
    public static var directory: URL {
        FileLayout.appSupportRoot.appendingPathComponent("Models/GGUF", isDirectory: true)
    }

    public static func fileURL(_ artifact: Artifact) -> URL {
        directory.appendingPathComponent(artifact.filename)
    }

    /// A download in progress. Kept beside the final name so a resumed
    /// download finds it, and so a half-written file can never be mistaken
    /// for an installed model.
    static func partialURL(_ artifact: Artifact) -> URL {
        directory.appendingPathComponent(artifact.filename + ".partial")
    }

    /// Whether this model is installed — by size, not just presence. A
    /// truncated file of the right name is not an installed model, and
    /// checking the digest on every launch would read a gigabyte.
    public static func isInstalled(_ artifact: Artifact) -> Bool {
        GGUFDownloader.size(of: fileURL(artifact)) == artifact.bytes
    }

    public static var installed: [Artifact] {
        all.filter { isInstalled($0) }
    }

    public static func remove(_ artifact: Artifact) {
        try? FileManager.default.removeItem(at: fileURL(artifact))
        try? FileManager.default.removeItem(at: partialURL(artifact))
        GGUFReceipt.forget(artifact)
        Task.detached(priority: .utility) { await GGUFRuntime.shared.unload() }
        Task { @MainActor in
            NotificationCenter.default.post(name: .gtSettingDidChange, object: "ggufModel")
        }
    }

    // MARK: - Verifying

    public enum InstallFailure: Error, Equatable {
        /// The bytes arrived but are not the file we pinned. Never promoted.
        case digestMismatch(expected: String, got: String)
        case wrongSize(expected: Int64, got: Int64)
        /// The file is not the model the catalog says it is.
        case wrongArchitecture(expected: String, got: String?)
        case transport(String)
        case cancelled
    }

    /// Checks a downloaded file against its pin, then against its own header,
    /// before it is allowed to become the installed model.
    ///
    /// Order matters: size first (free), then the digest (reads the file
    /// once), then the header (cheap, and catches a correctly-transferred file
    /// that is the wrong model — a repository that moved, or a pin copied
    /// against the wrong row).
    static func validate(_ url: URL, against artifact: Artifact) throws {
        // Stat the path, not `URL.resourceValues` — see `GGUFDownloader.size`.
        let size = GGUFDownloader.size(of: url)
        guard size == artifact.bytes else {
            throw InstallFailure.wrongSize(expected: artifact.bytes, got: size ?? -1)
        }
        let digest = try LocalModelReceipt.sha256(of: url)
        guard digest == artifact.sha256 else {
            throw InstallFailure.digestMismatch(expected: artifact.sha256, got: digest)
        }
        let header = try? GGUFHeader.read(at: url)
        // NB-Whisper's pinned file is a legacy whisper.cpp model, not GGUF, so
        // a header that will not parse is only fatal when one was expected.
        if artifact.filename.hasSuffix(".gguf") {
            guard header?.architecture == artifact.architecture else {
                throw InstallFailure.wrongArchitecture(
                    expected: artifact.architecture, got: header?.architecture
                )
            }
        }
    }
}
