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

using WhisperJot.Core.Settings;

namespace WhisperJot.Core.Presentation;

/// <summary>What leaves the PC with the settings as they are, for Settings › Privacy.</summary>
/// <param name="Audio">Where recordings go.</param>
/// <param name="Transcript">Where the transcript text goes.</param>
/// <param name="DictionaryTerms">Where Dictionary terms go.</param>
/// <param name="Footer">Who the app talks to, and that there is nobody else.</param>
public sealed record PrivacySummary(string Audio, string Transcript, string DictionaryTerms, string Footer)
{
    private const string Never = "No middleman server, no account, no analytics, no screenshots, no keystroke logging.";

    /// <summary>The summary for the chosen service.</summary>
    /// <param name="service">The service that transcribes.</param>
    /// <param name="toneMatching">
    /// Whether the tone pass runs: it is on and there is a Gemini key for it. It
    /// sends the transcript and the Dictionary's terms to Google whichever
    /// service transcribed, so an on-device service alone does not mean nothing leaves.
    /// </param>
    /// <param name="appName">The app's display name, from its identity.</param>
    public static PrivacySummary For(TranscriptionProvider service, bool toneMatching, string appName)
    {
        var name = service == TranscriptionProvider.Gguf ? "the model you chose" : service.DisplayName();
        var onThisPc = service.RunsOnThisPc();
        // Gemini's own tone pass goes to the host the audio already went to.
        var alsoGoogle = toneMatching && service != TranscriptionProvider.Gemini;
        var audio = onThisPc
            ? $"Never leaves this PC: {name} transcribes it here."
            : service == TranscriptionProvider.OpenRouter
            ? "Sent to OpenRouter, with your own key, and on to the company serving the model you pinned; your OpenRouter privacy settings decide which may receive it."
            : $"Sent to {name}, with your own key, to be transcribed.";
        var transcript = toneMatching
            ? "Sent to Google (Gemini), once, for tone matching."
            : "Never leaves this PC.";
        var terms = (onThisPc, alsoGoogle) switch
        {
            (true, true) => "Sent to Google (Gemini) for tone matching; applied on this PC otherwise.",
            (true, false) => $"Never leave this PC. {name} takes no hints, so your Dictionary's replacements correct names after it transcribes.",
            (false, true) => $"Sent with the audio to {name}, so names are spelled right as you speak, and to Google (Gemini) for tone matching.",
            (false, false) => $"Sent with the audio to {name}, so names are spelled right as you speak.",
        };
        var talksTo = (onThisPc, alsoGoogle) switch
        {
            (true, true) => "Recordings stay on this PC; only tone matching talks to Google (Gemini), with your own key.",
            (true, false) => $"{appName} downloaded {name} from huggingface.co once and needs no network to transcribe.",
            (false, true) => $"{appName} talks only to the service you picked and, for tone matching, Google (Gemini), with your own keys.",
            (false, false) => $"{appName} talks only to the service you picked, with your own key.",
        };
        return new PrivacySummary(audio, transcript, terms, $"{Never} {talksTo}");
    }
}
