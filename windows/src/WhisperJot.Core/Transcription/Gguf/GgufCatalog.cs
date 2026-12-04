// Copyright 2026 Google LLC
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

using System.Globalization;
using System.Security.Cryptography;

namespace WhisperJot.Core.Transcription.Gguf;

/// <summary>One pinned GGUF model file.</summary>
/// <param name="Id">The stable identifier, saved in settings and History.</param>
/// <param name="DisplayName">What Settings calls it.</param>
/// <param name="Summary">What it is for, in the user's terms.</param>
/// <param name="Repository">The Hugging Face repository.</param>
/// <param name="Revision">An immutable commit — never a branch, which would mean a different file tomorrow.</param>
/// <param name="FileName">The file inside that revision.</param>
/// <param name="Bytes">Its exact size.</param>
/// <param name="Sha256">Its publisher-stated digest, lowercase hex.</param>
/// <param name="Architecture">What the GGUF header must say.</param>
/// <param name="Languages">The languages it transcribes; empty means "nearly all".</param>
/// <param name="Licence">The licence the weights carry, for the credit Settings shows.</param>
/// <param name="StoredAs">
/// The name it has on this PC, when that must differ from <paramref name="FileName"/>:
/// two publishers may call different files the same.
/// </param>
public sealed record GgufModel(
    string Id,
    string DisplayName,
    string Summary,
    string Repository,
    string Revision,
    string FileName,
    long Bytes,
    string Sha256,
    string Architecture,
    IReadOnlyList<string> Languages,
    string Licence,
    string? StoredAs = null)
{
    /// <summary>The name it has on this PC.</summary>
    public string LocalName => StoredAs ?? FileName;

    /// <summary>Whether the user brought the file: it has no repository to download it from.</summary>
    public bool IsImported => Repository.Length == 0;

    /// <summary>Where the bytes come from. The revision is part of the path, so it cannot drift.</summary>
    public Uri DownloadUri => new(
        FormattableString.Invariant(
            $"https://huggingface.co/{Repository}/resolve/{Revision}/{FileName}"));
}

/// <summary>
/// The GGUF models this app offers, pinned to exact files.
/// </summary>
/// <remarks>
/// <para>
/// The same catalog as the macOS app's <c>GGUFCatalog</c>, and the two are
/// held together by <c>shared/vectors/gguf-catalog.json</c>: the Swift suite
/// generates it, this one replays it. A pin that drifted between the apps
/// would mean one platform fetching a model the other has never run, and the
/// user finding out as a digest mismatch after a gigabyte.
/// </para>
/// <para>
/// Compiled in rather than read from the vector at runtime, so nothing
/// deserializes a catalog on a user's machine and Native AOT stays happy. The
/// vector test is what keeps the two lists equal.
/// </para>
/// </remarks>
public static class GgufCatalog
{
    /// <summary>Every model on offer, in the order Settings lists them.</summary>
    public static IReadOnlyList<GgufModel> All { get; } =
    [
        new GgufModel(
            "whisper_large_v3_turbo", "Whisper Large v3 Turbo",
            "99 languages · the broadest coverage here",
            "handy-computer/whisper-large-v3-turbo-gguf",
            "d222c9f621c1128299248f2ded4d8a1820519780",
            "whisper-large-v3-turbo-Q8_0.gguf", 886_381_824,
            "d5e65f2b0828802ae2c231673d31982cebe3a778c95d9494a9f3efee6bd17448",
            "whisper", [], "MIT"),
        new GgufModel(
            "qwen3_asr_06b", "Qwen3-ASR 0.6B",
            "30 languages · Arabic, Japanese, Korean, Thai, Vietnamese",
            "handy-computer/Qwen3-ASR-0.6B-gguf",
            "e4e16599b900eb0cb36e524514756bb92eb092b7",
            "Qwen3-ASR-0.6B-Q8_0.gguf", 850_423_456,
            "f081b2d5e23bd669d92cc331d722a8a0681943b8e6f34b48996fd5c319b5acd8",
            "qwen3_asr",
            [
                "zh", "en", "yue", "ar", "de", "fr", "es", "pt", "id", "it", "ko", "ru", "th",
                "vi", "ja", "tr", "hi", "ms", "nl", "sv", "da", "fi", "pl", "cs", "fil", "fa",
                "el", "ro", "hu", "mk",
            ],
            "Apache-2.0"),
        new GgufModel(
            "sensevoice_small", "SenseVoice Small",
            "Chinese, Cantonese, English, Japanese, Korean · the lightest model here",
            "handy-computer/SenseVoiceSmall-gguf",
            "4a08b8e900b38a977e32eb08d5d0697d6e72ba04",
            "SenseVoiceSmall-Q8_0.gguf", 252_684_608,
            "6c759ee4c9748c9b3f7a5a60ca74f0f7e685fb9d45d1378fce7cfd62f59adf29",
            "sensevoice", ["zh", "yue", "en", "ja", "ko"], "MIT"),
        new GgufModel(
            "granite_speech_5", "Granite Speech 5.0",
            "7 languages · cased and punctuated",
            "17slever17/granite-speech-5.0-470m-turboctc-multilingual-GGUF",
            "62f64d9d5ad35989b06caf199cafe7155944a22b",
            "granite-speech-5.0-470m-turboctc-multilingual-Q8_0.gguf", 505_663_136,
            "f3efdc05b85b3a764bb5bb7022e69f61cafcecc11605c881c6396a6ed07ec91b",
            "granite_speech5_ctc", ["en", "fr", "de", "es", "pt", "it", "ja"], "Apache-2.0"),
        new GgufModel(
            "gigaam_v3", "GigaAM v3",
            "Russian only · cased and punctuated",
            "handy-computer/gigaam-v3-e2e-rnnt-gguf",
            "3efd5b39882ceadca5570a8fb9fa1a2c801d6d6d",
            "gigaam-v3-e2e-rnnt-Q8_0.gguf", 273_724_832,
            "78d63b47723b7f8d78c6113a6ef983b5a86e2a86f6c273e1f5cb6967b1c4467a",
            "gigaam", ["ru"], "MIT"),
        new GgufModel(
            "nb_whisper_medium", "NB-Whisper Medium",
            "Norwegian · the National Library of Norway's model",
            "NbAiLab/nb-whisper-medium",
            "0ed074d5985bd56ca4140159a9dbffbc3fb5117e",
            "ggml-model-q5_0.bin", 539_212_484,
            "18733de634af639a43b0f8c5f5a2ea0920de4c5b32a5570ec130981581c0e5e7",
            "whisper", ["no", "nb", "nn"], "Apache-2.0"),
        new GgufModel(
            "ivrit_whisper_large_v3_turbo", "ivrit.ai Whisper Large v3 Turbo",
            "Hebrew · ivrit.ai's fine-tune",
            "adolan/ivrit-whisper-large-v3-turbo-gguf",
            "a12befaff80add995ac6a8fe10cbb7f38438c7b5",
            "ivrit-whisper-large-v3-turbo-Q8_0.gguf", 886_381_536,
            "23756afa3d3c52cd3cb55e259c8373373eba6d19c3858a67531ba2772b7f272f",
            "whisper", ["he"], "Apache-2.0"),
    ];

    /// <summary>The model with this id, or null when a newer build saved one this one lacks.</summary>
    public static GgufModel? Find(string? id) =>
        id is null ? null : All.FirstOrDefault(model => model.Id == id);

    /// <summary>
    /// Models that transcribe <paramref name="language"/>. An empty language
    /// list means "nearly all", so those are always candidates.
    /// </summary>
    public static IReadOnlyList<GgufModel> RecommendedFor(string language) =>
        [.. All.Where(model => model.Languages.Count == 0 || model.Languages.Contains(language))];

    /// <summary>Where downloaded models live, under the app's own data folder.</summary>
    public static string Directory(FileLayoutRoot root) =>
        Path.Combine(root.Root, "Models", "GGUF");

    /// <summary>The installed model's path.</summary>
    public static string FilePath(FileLayoutRoot root, GgufModel model) =>
        Path.Combine(Directory(root), model.LocalName);

    /// <summary>A download in progress, kept beside the final name so a resume finds it.</summary>
    public static string PartialPath(FileLayoutRoot root, GgufModel model) =>
        FilePath(root, model) + ".partial";

    /// <summary>
    /// Whether the model is installed, judged by size. A truncated file of the
    /// right name is not an installed model, and hashing a gigabyte on every
    /// launch to find out is not an option — that is what the receipt is for.
    /// </summary>
    public static bool IsInstalled(FileLayoutRoot root, GgufModel model) =>
        Size(FilePath(root, model)) == model.Bytes;

    /// <summary>A file's size, or -1 when it is not there.</summary>
    public static long Size(string path)
    {
        var info = new FileInfo(path);
        return info.Exists ? info.Length : -1;
    }

    /// <summary>SHA-256 of a whole file, lowercase hex, streamed.</summary>
    public static async Task<string> DigestAsync(string path, CancellationToken cancellationToken)
    {
        await using var stream = File.OpenRead(path);
        var hash = await SHA256.HashDataAsync(stream, cancellationToken).ConfigureAwait(false);
        return Convert.ToHexStringLower(hash);
    }

    /// <summary>
    /// Checks a file against its pin before it may become the installed model:
    /// size first (free), then the digest.
    /// </summary>
    /// <exception cref="GgufInstallException">The file is not what was pinned.</exception>
    public static async Task ValidateAsync(
        string path, GgufModel model, CancellationToken cancellationToken)
    {
        var size = Size(path);
        if (size != model.Bytes)
        {
            throw new GgufInstallException(
                string.Create(
                    CultureInfo.InvariantCulture,
                    $"{model.DisplayName} is {size} bytes, expected {model.Bytes}."));
        }

        var digest = await DigestAsync(path, cancellationToken).ConfigureAwait(false);
        if (!string.Equals(digest, model.Sha256, StringComparison.Ordinal))
        {
            throw new GgufInstallException($"{model.DisplayName} does not match its published digest.");
        }
    }
}

/// <summary>Where this app keeps its data. Passed in so nothing here reads a global.</summary>
/// <param name="Root">The data folder.</param>
public sealed record FileLayoutRoot(string Root);

/// <summary>A model that could not be installed.</summary>
public sealed class GgufInstallException : Exception
{
    /// <summary>Says what was wrong with the file.</summary>
    /// <param name="message">What to tell the user.</param>
    public GgufInstallException(string message) : base(message)
    {
    }

    /// <summary>Wraps the failure underneath.</summary>
    /// <param name="message">What to tell the user.</param>
    /// <param name="inner">The cause.</param>
    public GgufInstallException(string message, Exception inner) : base(message, inner)
    {
    }

    /// <summary>Required by the analyzers; prefer the message overloads.</summary>
    public GgufInstallException()
    {
    }
}
