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

using System.Security.Cryptography;
using System.Text;
using WhisperJot.Core.Secrets;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription.Gguf;

namespace WhisperJot.Core.Transcription;

/// <summary>A request's settings are fixed before any work can suspend. Keys stay in the secret store.</summary>
public sealed record TranscriptionSelection
{
    private readonly Func<SettingsSnapshot> _current;
    private readonly Func<SecretAccount, long> _version;
    private readonly long _keyVersion;
    private readonly long _toneVersion;

    private TranscriptionSelection(SettingsSnapshot settings, IReadOnlyList<GgufModel> imported,
        string systemLanguage, Func<SettingsSnapshot> current, Func<SecretAccount, long> version)
    {
        _current = current;
        _version = version;
        Provider = settings.TranscriptionProvider;
        _keyVersion = Provider.SecretAccount() is { } account ? version(account) : 0;
        _toneVersion = !settings.SmartCleanupPass ? 0
            : Provider == TranscriptionProvider.Gemini ? _keyVersion : version(SecretAccount.Gemini);
        Policy = settings.TranscriptionPolicy with { Languages = new SpokenLanguages([.. settings.SpokenLanguageCodes]) };
        MicrosoftResource = settings.MicrosoftResource.Trim();
        if (Provider.RunsOnThisPc())
        {
            LocalModel = LocalModels.Chosen(Provider, settings, imported, systemLanguage);
            if (LocalModel is { } model)
            {
                LocalLanguage = LocalModels.LanguageHint(model, DictationLanguages.InUse(settings, systemLanguage), systemLanguage);
            }
        }
        var pin = settings.ModelOverride(Provider);
        ModelId = Provider switch
        {
            TranscriptionProvider.Gemini => Policy.Gemini.TranscribeModel,
            TranscriptionProvider.OpenRouter => OpenRouterApi.ResolveModel(pin),
            TranscriptionProvider.Microsoft => GeminiConfig.ResolveModel(pin, MicrosoftApi.DefaultModel),
            TranscriptionProvider.OpenAI => GeminiConfig.ResolveModel(pin, OpenAIApi.DefaultModel),
            TranscriptionProvider.ElevenLabs => GeminiConfig.ResolveModel(pin, ElevenLabsApi.DefaultModel),
            TranscriptionProvider.Xai => GeminiConfig.ResolveModel(pin, GrokApi.DefaultModel),
            TranscriptionProvider.Meta => GeminiConfig.ResolveModel(pin, MetaApi.DefaultModel),
            TranscriptionProvider.Gguf or TranscriptionProvider.Parakeet => LocalModel?.Id ?? LocalModelEngine.NoModel,
            _ => throw new ArgumentOutOfRangeException(nameof(settings)),
        };
    }

    /// <summary>Capture the chosen service and the information needed to detect revoked authorization.</summary>
    public static TranscriptionSelection Capture(SettingsSnapshot settings, IReadOnlyList<GgufModel>? imported = null,
        string? systemLanguage = null, Func<SettingsSnapshot>? currentSettings = null, Func<SecretAccount, long>? credentialVersion = null)
    {
        ArgumentNullException.ThrowIfNull(settings);
        return new TranscriptionSelection(settings, imported ?? [], systemLanguage ?? DictationLanguages.System(),
            currentSettings ?? (() => settings), credentialVersion ?? (_ => 0));
    }

    /// <summary>The service authorized at key-down or Retry.</summary>
    public TranscriptionProvider Provider { get; }

    /// <summary>The selected model, even if a different one is selected before the reply.</summary>
    public string ModelId { get; }

    /// <summary>The language, formatting and Gemini settings for this request.</summary>
    public TranscriptionPolicy Policy { get; private init; }

    /// <summary>The Azure resource whose key will be used.</summary>
    public string MicrosoftResource { get; }

    /// <summary>The chosen local model, or null if it is unavailable.</summary>
    public GgufModel? LocalModel { get; }

    /// <summary>The language hint for that model.</summary>
    public string? LocalLanguage { get; }

    /// <summary>Recheck the key generation and any user-configurable host at every dispatch.</summary>
    public bool IsAuthorized()
    {
        if (StillPresent?.Invoke() == false)
        {
            return false;
        }
        if (Provider.SecretAccount() is not { } account)
        {
            return true;
        }
        return _keyVersion != long.MinValue && _keyVersion == _version(account) && Provider switch
        {
            TranscriptionProvider.Gemini => SameGateway(_current()),
            TranscriptionProvider.Microsoft => string.Equals(MicrosoftResource, _current().MicrosoftResource.Trim(), StringComparison.OrdinalIgnoreCase),
            _ => true,
        };
    }

    /// <summary>Disabling tone matching or changing its destination takes effect even during recognition.</summary>
    public bool CanClean()
    {
        if (!Policy.CleanupPass || _toneVersion == long.MinValue || StillPresent?.Invoke() == false || _toneVersion != _version(SecretAccount.Gemini))
        {
            return false;
        }
        var current = _current();
        return current.SmartCleanupPass && SameGateway(current);
    }

    /// <summary>Compare two captured choices without reading Credential Manager during row reconciliation.</summary>
    public bool SameDestination(TranscriptionSelection other)
    {
        ArgumentNullException.ThrowIfNull(other);
        return Provider == other.Provider && ModelId == other.ModelId && _keyVersion == other._keyVersion
            && (Provider != TranscriptionProvider.Microsoft
                || string.Equals(MicrosoftResource, other.MicrosoftResource, StringComparison.OrdinalIgnoreCase))
            && (Provider != TranscriptionProvider.Gemini || Policy.Gemini.Endpoint.AbsoluteUri == other.Policy.Gemini.Endpoint.AbsoluteUri)
            && Policy.CleanupPass == other.Policy.CleanupPass
            && (!Policy.CleanupPass || (_toneVersion == other._toneVersion
                && Policy.Gemini.Endpoint.AbsoluteUri == other.Policy.Gemini.Endpoint.AbsoluteUri));
    }

    internal long CredentialVersion => _keyVersion;

    private Func<bool>? StillPresent { get; init; }

    internal TranscriptionSelection ForRecording(string folder, Guid id) =>
        this with { StillPresent = () => History.SessionMetaFile.TryRead(folder)?.Id == id };

    internal TranscriptionSelection WithoutCleanup() => Policy.CleanupPass
        ? this with { Policy = Policy with { CleanupPass = false } } : this;

    internal string? RequestedModel => Provider == TranscriptionProvider.OpenRouter ? ModelId : null;

    internal string? EndpointId => Provider switch
    {
        TranscriptionProvider.Gemini => Fingerprint(Policy.Gemini.Endpoint.AbsoluteUri),
        // Match the Mac's host-label rule even for malformed preferences.
        // System.Text.Ascii.IsValid(ReadOnlySpan<char>), Microsoft Learn, 2026-12-31.
        TranscriptionProvider.Microsoft => Fingerprint(
            Ascii.IsValid(MicrosoftResource) ? MicrosoftResource.ToUpperInvariant() : MicrosoftResource),
        _ => null,
    };

    internal string? ToneEndpointId => Policy.CleanupPass ? Fingerprint(Policy.Gemini.Endpoint.AbsoluteUri) : null;

    private bool SameGateway(SettingsSnapshot settings) => string.Equals(
        (settings.UsableEndpoint ?? GeminiConfig.DefaultEndpoint).AbsoluteUri, Policy.Gemini.Endpoint.AbsoluteUri, StringComparison.Ordinal);

    // Keep custom gateway URLs, including any query, out of History. Microsoft
    // Learn, SHA256.HashData (2026-12-30), same base64 representation as Swift.
    private static string Fingerprint(string value) => Convert.ToBase64String(SHA256.HashData(Encoding.UTF8.GetBytes(value)));

    /// <inheritdoc />
    public override string ToString() => Provider.StableId();
}
