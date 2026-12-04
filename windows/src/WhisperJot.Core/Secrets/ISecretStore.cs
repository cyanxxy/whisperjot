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

using System.Collections.Concurrent;

namespace WhisperJot.Core.Secrets;

/// <summary>One stored API key per transcription service.</summary>
public enum SecretAccount
{
    /// <summary>Gemini: transcription, and the optional tone pass for every service.</summary>
    Gemini,
    /// <summary>Meta Model API.</summary>
    Meta,
    /// <summary>Azure Speech (Microsoft MAI-Transcribe-2.5).</summary>
    Microsoft,
    /// <summary>ElevenLabs.</summary>
    ElevenLabs,
    /// <summary>OpenAI.</summary>
    OpenAI,
    /// <summary>xAI.</summary>
    Xai,
    /// <summary>OpenRouter.</summary>
    OpenRouter,
}

/// <summary>Stable names for <see cref="SecretAccount"/>.</summary>
public static class SecretAccountIds
{
    /// <summary>
    /// The account's stored name. These are the macOS Keychain account names,
    /// and like them they never change once shipped: renaming one orphans every
    /// user's saved key.
    /// </summary>
    public static string StableId(this SecretAccount account) => account switch
    {
        SecretAccount.Gemini => "gemini-api-key",
        SecretAccount.Meta => "meta-model-api-key",
        SecretAccount.Microsoft => "azure-speech-key",
        SecretAccount.ElevenLabs => "elevenlabs-api-key",
        SecretAccount.OpenAI => "openai-api-key",
        SecretAccount.Xai => "xai-api-key",
        SecretAccount.OpenRouter => "openrouter-api-key",
        _ => throw new ArgumentOutOfRangeException(nameof(account), account, null),
    };

    /// <summary>What the key is called in Settings.</summary>
    public static string Label(this SecretAccount account) => account switch
    {
        SecretAccount.Gemini => "Gemini API key",
        SecretAccount.Meta => "Meta Model API key",
        SecretAccount.Microsoft => "Azure Speech key",
        SecretAccount.ElevenLabs => "ElevenLabs API key",
        SecretAccount.OpenAI => "OpenAI API key",
        SecretAccount.Xai => "xAI API key",
        SecretAccount.OpenRouter => "OpenRouter API key",
        _ => throw new ArgumentOutOfRangeException(nameof(account), account, null),
    };
}

/// <summary>
/// Where API keys live: the OS secret store only (Windows Credential Manager
/// in the app), never settings files, logs or fixtures. Values are never logged.
/// </summary>
public interface ISecretStore
{
    /// <summary>A key was saved or deleted. The app re-drains the retry queue on it.</summary>
    event EventHandler<SecretChangedEventArgs>? Changed;

    /// <summary>The stored key, or null.</summary>
    string? Read(SecretAccount account);

    /// <summary>Saves <paramref name="secret"/>, replacing any previous one.</summary>
    void Save(SecretAccount account, string secret);

    /// <summary>Removes the key; false when there was none.</summary>
    bool Delete(SecretAccount account);

    /// <summary>True when a non-empty key is stored.</summary>
    bool Has(SecretAccount account);
}

/// <summary>A process-lifetime store, for tests and for running without an OS store.</summary>
public sealed class InMemorySecretStore : ISecretStore
{
    private readonly ConcurrentDictionary<SecretAccount, string> _secrets = new();

    /// <inheritdoc />
    public event EventHandler<SecretChangedEventArgs>? Changed;

    /// <inheritdoc />
    public string? Read(SecretAccount account) => _secrets.TryGetValue(account, out var secret) ? secret : null;

    /// <inheritdoc />
    public void Save(SecretAccount account, string secret)
    {
        ArgumentException.ThrowIfNullOrEmpty(secret);
        _secrets[account] = secret;
        Changed?.Invoke(this, new SecretChangedEventArgs(account));
    }

    /// <inheritdoc />
    public bool Delete(SecretAccount account)
    {
        if (!_secrets.TryRemove(account, out _))
        {
            return false;
        }
        Changed?.Invoke(this, new SecretChangedEventArgs(account));
        return true;
    }

    /// <inheritdoc />
    public bool Has(SecretAccount account) => !string.IsNullOrEmpty(Read(account));
}

/// <summary>A stored key was saved or deleted.</summary>
public sealed class SecretChangedEventArgs(SecretAccount account) : EventArgs
{
    /// <summary>Whose key changed.</summary>
    public SecretAccount Account { get; } = account;
}
