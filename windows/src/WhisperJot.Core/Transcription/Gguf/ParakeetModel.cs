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

namespace WhisperJot.Core.Transcription.Gguf;

/// <summary>
/// NVIDIA Parakeet TDT 0.6B v3, the model behind the Parakeet service on Windows.
/// </summary>
/// <remarks>
/// <para>
/// The macOS app runs Parakeet as Core ML through FluidAudio, which has no
/// Windows counterpart. Here it is the same weights converted to GGUF and run
/// by transcribe.cpp, the library the GGUF models already use — which is how
/// Hex runs Parakeet on Windows (<c>anomalyco/hex</c>,
/// <c>transcription/artifacts.rs</c>, MIT, read 2026-11-15). The pin is
/// theirs, re-checked against the Hugging Face API the same day: the Q8_0
/// file at that commit is 739,508,576 bytes with this SHA-256, and the card
/// says CC-BY-4.0, base model <c>nvidia/parakeet-tdt-0.6b-v3</c>.
/// </para>
/// <para>
/// Q8_0, not F16: half the download for no measurable loss on this
/// architecture, and the quantization Hex ships.
/// </para>
/// <para>
/// Not in <see cref="GgufCatalog"/>: that list is held equal to the macOS
/// app's GGUF catalog by a shared vector, and on macOS Parakeet is a service
/// of its own rather than a GGUF model.
/// </para>
/// </remarks>
public static class ParakeetModel
{
    /// <summary>The 25 European languages v3 transcribes, detected from the audio.</summary>
    public static IReadOnlyList<string> Languages { get; } =
    [
        "bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu", "it", "lv", "lt", "mt",
        "pl", "pt", "ro", "ru", "sk", "sl", "es", "sv", "uk",
    ];

    /// <summary>
    /// The pinned file. The id is what the macOS app records in History for
    /// the same model, so a row reads the same on both.
    /// </summary>
    public static GgufModel V3 { get; } = new(
        "parakeet-tdt-0.6b-v3", "NVIDIA Parakeet TDT 0.6B v3",
        "25 European languages · runs on this PC, 740 MB",
        "handy-computer/parakeet-tdt-0.6b-v3-gguf",
        "85ac09ea12fc4b1112fa76810059364bc6adc9de",
        "parakeet-tdt-0.6b-v3-Q8_0.gguf", 739_508_576,
        "5859f77944efcd8eafa23a6350731960b2b55b2203df51f319665c807d802cc7",
        "parakeet", Languages, "CC-BY-4.0");
}
