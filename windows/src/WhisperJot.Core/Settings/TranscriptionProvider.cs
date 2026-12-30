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

using WhisperJot.Core.Secrets;

namespace WhisperJot.Core.Settings;

/// <summary>Which service turns the recording into text.</summary>
public enum TranscriptionProvider
{
    /// <summary>Gemini Transcribe 1: the product, and the default.</summary>
    Gemini,
    /// <summary>Meta's Muse Voice Transcribe on the Meta Model API.</summary>
    Meta,
    /// <summary>Microsoft MAI-Transcribe-2.5 on an Azure Speech resource; live is MAI-Transcribe-2-Streaming.</summary>
    Microsoft,
    /// <summary>ElevenLabs Scribe.</summary>
    ElevenLabs,
    /// <summary>OpenAI GPT-Transcribe.</summary>
    OpenAI,
    /// <summary>xAI Grok Voice Transcribe 2.0; streams too.</summary>
    Xai,
    /// <summary>OpenRouter: many vendors' transcription models behind one key; the model is picked from its catalog in Transcription.</summary>
    OpenRouter,
    /// <summary>NVIDIA Parakeet TDT 0.6B v3, on this PC. No key, no network once downloaded.</summary>
    Parakeet,
    /// <summary>Another on-device model: a GGUF file on transcribe.cpp. No key, no network once downloaded.</summary>
    Gguf,
}

/// <summary>Facts about each <see cref="TranscriptionProvider"/>.</summary>
public static class TranscriptionProviderInfo
{
    private static readonly (TranscriptionProvider Provider, string Id)[] Ids =
    [
        (TranscriptionProvider.Gemini, "gemini"),
        (TranscriptionProvider.Meta, "meta"),
        (TranscriptionProvider.Microsoft, "microsoft"),
        (TranscriptionProvider.ElevenLabs, "elevenLabs"),
        (TranscriptionProvider.OpenAI, "openAI"),
        (TranscriptionProvider.Xai, "xai"),
        (TranscriptionProvider.OpenRouter, "openRouter"),
        (TranscriptionProvider.Parakeet, "parakeet"),
        (TranscriptionProvider.Gguf, "gguf"),
    ];

    /// <summary>The stored name; the macOS app's raw values, which never change once shipped.</summary>
    public static string StableId(this TranscriptionProvider provider)
    {
        foreach (var (candidate, id) in Ids)
        {
            if (candidate == provider)
            {
                return id;
            }
        }
        throw new ArgumentOutOfRangeException(nameof(provider), provider, null);
    }

    /// <summary>Parses a stored name; false for one this build does not know.</summary>
    public static bool TryParse(string? id, out TranscriptionProvider provider)
    {
        foreach (var (candidate, name) in Ids)
        {
            if (string.Equals(name, id, StringComparison.Ordinal))
            {
                provider = candidate;
                return true;
            }
        }
        provider = default;
        return false;
    }

    /// <summary>The stored key this service needs; null for the local model.</summary>
    public static SecretAccount? SecretAccount(this TranscriptionProvider provider) => provider switch
    {
        TranscriptionProvider.Gemini => Secrets.SecretAccount.Gemini,
        TranscriptionProvider.Meta => Secrets.SecretAccount.Meta,
        TranscriptionProvider.Microsoft => Secrets.SecretAccount.Microsoft,
        TranscriptionProvider.ElevenLabs => Secrets.SecretAccount.ElevenLabs,
        TranscriptionProvider.OpenAI => Secrets.SecretAccount.OpenAI,
        TranscriptionProvider.Xai => Secrets.SecretAccount.Xai,
        TranscriptionProvider.OpenRouter => Secrets.SecretAccount.OpenRouter,
        TranscriptionProvider.Parakeet or TranscriptionProvider.Gguf => null,
        _ => throw new ArgumentOutOfRangeException(nameof(provider), provider, null),
    };

    /// <summary>The company, for status lines ("Couldn't reach …").</summary>
    public static string DisplayName(this TranscriptionProvider provider) => provider switch
    {
        TranscriptionProvider.Gemini => "Gemini",
        TranscriptionProvider.Meta => "Meta Muse",
        TranscriptionProvider.Microsoft => "Microsoft",
        TranscriptionProvider.ElevenLabs => "ElevenLabs",
        TranscriptionProvider.OpenAI => "OpenAI",
        TranscriptionProvider.Xai => "Grok",
        TranscriptionProvider.OpenRouter => "OpenRouter",
        TranscriptionProvider.Parakeet => "Parakeet",
        TranscriptionProvider.Gguf => "Local model",
        _ => throw new ArgumentOutOfRangeException(nameof(provider), provider, null),
    };

    /// <summary>The model, for the picker.</summary>
    public static string ModelName(this TranscriptionProvider provider) => provider switch
    {
        TranscriptionProvider.Gemini => "Gemini Transcribe 1",
        TranscriptionProvider.Meta => "Meta Muse Voice Transcribe",
        TranscriptionProvider.Microsoft => "Microsoft MAI-Transcribe-2.5",
        TranscriptionProvider.ElevenLabs => "ElevenLabs Scribe v3",
        TranscriptionProvider.OpenAI => "OpenAI GPT-Transcribe",
        TranscriptionProvider.Xai => "xAI Grok Voice Transcribe 2.0",
        // The slug is the only name every model in its catalog has.
        TranscriptionProvider.OpenRouter => Transcription.OpenRouterApi.DefaultModel,
        TranscriptionProvider.Parakeet => "NVIDIA Parakeet (on this PC)",
        TranscriptionProvider.Gguf => "A model on this PC",
        _ => throw new ArgumentOutOfRangeException(nameof(provider), provider, null),
    };

    /// <summary>Where a key for the service is made, for a link in Settings; null for the model on this PC.</summary>
    public static Uri? KeyPage(this TranscriptionProvider provider) => provider switch
    {
        TranscriptionProvider.Gemini => new Uri("https://aistudio.google.com/apikey"),
        TranscriptionProvider.Meta => new Uri("https://dev.meta.ai"),
        TranscriptionProvider.Microsoft => new Uri("https://portal.azure.com"),
        TranscriptionProvider.ElevenLabs => new Uri("https://elevenlabs.io/app/settings/api-keys"),
        TranscriptionProvider.OpenAI => new Uri("https://platform.openai.com/api-keys"),
        TranscriptionProvider.Xai => new Uri("https://console.x.ai"),
        TranscriptionProvider.OpenRouter => new Uri("https://openrouter.ai/settings/keys"),
        TranscriptionProvider.Parakeet or TranscriptionProvider.Gguf => null,
        _ => throw new ArgumentOutOfRangeException(nameof(provider), provider, null),
    };

    /// <summary>Whether the service is a model on this PC: no key, and the audio never leaves.</summary>
    public static bool RunsOnThisPc(this TranscriptionProvider provider) =>
        provider is TranscriptionProvider.Parakeet or TranscriptionProvider.Gguf;

    /// <summary>Whether live transcription has a streaming API to use.</summary>
    public static bool SupportsLive(this TranscriptionProvider provider) =>
        provider is TranscriptionProvider.Gemini or TranscriptionProvider.Microsoft or TranscriptionProvider.Xai;

    /// <summary>Whether the Smart transcription switch does anything: the service has its own filler-removing mode.</summary>
    public static bool SupportsSmart(this TranscriptionProvider provider) =>
        provider is TranscriptionProvider.Gemini or TranscriptionProvider.Microsoft
            or TranscriptionProvider.ElevenLabs or TranscriptionProvider.Xai;

    /// <summary>
    /// Why a typed model cannot be pinned for this service, or null if it can.
    /// OpenRouter's names carry a vendor (<c>openai/whisper-1</c>); every other
    /// service's are a bare name that may be spliced into a request path.
    /// </summary>
    public static string? ModelOverrideProblem(this TranscriptionProvider provider, string raw) =>
        provider == TranscriptionProvider.OpenRouter
            ? Transcription.OpenRouterApi.IsBatchOnly(raw)
                ? "Choose a synchronous model. Batch models cannot accept a dictation."
                : Transcription.OpenRouterApi.ModelProblem(raw)
            : Transcription.GeminiConfig.ModelOverrideProblem(raw);
}
