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

using System.Text.Json.Serialization;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Transcription;
using WhisperJot.Core.Transcription.Gguf;

namespace WhisperJot.Core.Settings;

/// <summary>
/// How a dictation is formatted. Two independent flags rather than one
/// three-valued enum, because all four combinations are meaningful: native
/// smart off with the cleanup pass on is the exact pipeline Jot shipped before
/// native smart existed, and it must stay reachable if smart mode regresses.
/// </summary>
/// <param name="NativeSmart">The service's own smart mode (fillers removed, self-corrections collapsed).</param>
/// <param name="CleanupPass">The opt-in second pass through the cleanup model, which carries per-app tone.</param>
public sealed record FormattingPolicy(bool NativeSmart, bool CleanupPass);

/// <summary>
/// Every setting, as one immutable value. Readers take <see cref="SettingsStore.Current"/>
/// once per dictation, so a toggle flipped mid-flight cannot change the rules a
/// transcript is being produced under. Missing keys read as these defaults, so
/// files written by older or newer builds load.
/// </summary>
public sealed record SettingsSnapshot
{
    /// <summary>Gate trips this close together count toward auto-degrade.</summary>
    public static readonly TimeSpan GateTripWindow = TimeSpan.FromHours(24);

    /// <summary>
    /// True once onboarding finished, so a deliberate "I'll add it later" does
    /// not re-trap the user in the wizard every launch.
    /// </summary>
    public bool HasCompletedOnboarding { get; init; }

    /// <summary>
    /// Which service transcribes. An unknown stored value (a newer build's
    /// provider) reads as Gemini, so a downgrade never points dictation at nothing.
    /// </summary>
    [JsonConverter(typeof(TranscriptionProviderJsonConverter))]
    public TranscriptionProvider TranscriptionProvider { get; init; } = TranscriptionProvider.Gemini;

    /// <summary>Native smart transcription: the default path.</summary>
    public bool SmartTranscription { get; init; } = true;

    /// <summary>
    /// The opt-in tone pass. Off by default: it costs a round trip and sends
    /// the transcript text a second time.
    /// </summary>
    public bool SmartCleanupPass { get; init; }

    /// <summary>
    /// Escape hatch back to the pre-interactions Gemini transport: verbatim
    /// plus the optional tone pass, since smart mode returns an empty
    /// transcript there.
    /// </summary>
    public bool UseLegacyTranscribeEndpoint { get; init; }

    /// <summary>
    /// Experimental live streaming. Never risks words: the recording is written
    /// exactly as before, and a stream that ends any way but cleanly is
    /// discarded in favour of the batch upload.
    /// </summary>
    public bool LiveTranscription { get; init; }

    /// <summary>
    /// Experimental: judge speech relative to the room instead of fixed
    /// thresholds. One key gates every noise behaviour; the measurements are
    /// recorded either way.
    /// </summary>
    public bool ExperimentalNoiseHandling { get; init; }

    /// <summary>The dictation key.</summary>
    [JsonConverter(typeof(HotkeyKeyJsonConverter))]
    public HotkeyKey HotkeyKey { get; init; } = HotkeyKeyPolicy.Default;

    /// <summary>
    /// Double-tap the dictation key to lock hands-free. Off by default: firm
    /// taps routinely exceed the hold threshold. Space-while-holding is the
    /// timing-free gesture.
    /// </summary>
    public bool DoubleTapLock { get; init; }

    /// <summary>Show the resting indicator when idle; off means the pill appears only while dictating.</summary>
    public bool ShowIdleIndicator { get; init; } = true;

    /// <summary>Earcons.</summary>
    public bool SoundsEnabled { get; init; } = true;

    /// <summary>Learn Dictionary words from the user's own fixes. Local only; on by default.</summary>
    public bool LearnFromEdits { get; init; } = true;

    /// <summary>
    /// Send names and terms from the target window as vocabulary hints. Off by
    /// default: it reads text the user didn't write for this app.
    /// </summary>
    public bool UseScreenContext { get; init; }

    /// <summary>
    /// Days to keep audio (transcripts are kept until deleted).
    /// <see cref="History.RetentionPolicy.KeepForever"/> is 0,
    /// <see cref="History.RetentionPolicy.NeverKeep"/> is -1.
    /// </summary>
    public int AudioRetentionDays { get; init; } = 7;

    /// <summary>A Gemini endpoint override, raw as typed. See <see cref="UsableEndpoint"/>.</summary>
    public string? EndpointOverride { get; init; }

    /// <summary>The Gemini transcription model override, raw as typed.</summary>
    public string? TranscribeModelOverride { get; init; }

    /// <summary>The Gemini cleanup model override, raw as typed.</summary>
    public string? CleanupModelOverride { get; init; }

    /// <summary>Pinned models for the other services, keyed by <see cref="TranscriptionProviderInfo.StableId"/>.</summary>
    public IReadOnlyDictionary<string, string> ModelOverrides { get; init; } = new Dictionary<string, string>();

    /// <summary>The Azure resource that serves MAI-Transcribe-2: its name, which both endpoints are built from. Not a secret.</summary>
    public string MicrosoftResource { get; init; } = "";

    /// <summary>The Foundry deployment name for live; null means the engine's default.</summary>
    public string? MicrosoftStreamingDeployment { get; init; }

    /// <summary>Which Parakeet transcribes, by its id; null is the first one.</summary>
    public string? ParakeetVariant { get; init; }

    /// <summary>Which other on-device model transcribes, by its id; null is the first choice for the language.</summary>
    public string? GgufModelId { get; init; }

    /// <summary>The language the on-device models are told, or "auto"; empty follows Windows.</summary>
    public string DictationLanguage { get; init; } = "";

    /// <summary>Where on-device models run.</summary>
    [JsonConverter(typeof(GgufDeviceJsonConverter))]
    public GgufDevice LocalDevice { get; init; } = GgufDevice.Auto;

    /// <summary>Minutes after which an unused on-device model gives its memory back; 0 keeps it loaded.</summary>
    public int LocalModelIdleMinutes { get; init; }

    /// <summary>
    /// Drop a recording in which the speech detector hears nobody, before any
    /// service is asked. On, as on macOS; without the detector it does nothing.
    /// </summary>
    public bool SpeechGate { get; init; } = true;

    /// <summary>When the validation gate rejected a cleanup; three within <see cref="GateTripWindow"/> auto-degrade.</summary>
    public IReadOnlyList<DateTimeOffset> GateTrips { get; init; } = [];

    /// <summary>The formatting flags together.</summary>
    [JsonIgnore]
    public FormattingPolicy FormattingPolicy => new(SmartTranscription, SmartCleanupPass);

    /// <summary>
    /// Live streams only where the chosen service has a streaming API. On Gemini
    /// it also needs the interactions-era transport: rather than let the legacy
    /// hatch and live contradict each other silently, the hatch wins.
    /// </summary>
    [JsonIgnore]
    public bool LiveTranscriptionActive =>
        LiveTranscription && TranscriptionProvider.SupportsLive()
        && (TranscriptionProvider != TranscriptionProvider.Gemini || !UseLegacyTranscribeEndpoint);

    /// <summary>
    /// The endpoint override when it is usable, else null. The single predicate
    /// the Settings warning and the effective config share, or one of them lies
    /// about which endpoint is in use.
    /// </summary>
    [JsonIgnore]
    public Uri? UsableEndpoint => UsableEndpointUri(EndpointOverride);

    /// <summary>
    /// The model a service transcribes with when the user pinned one: Gemini's
    /// is <see cref="TranscribeModelOverride"/>, an on-device service's is the
    /// model chosen for it. The value is
    /// trimmed but not validated: the engine that splices it into a request owns
    /// that rule.
    /// </summary>
    public string? ModelOverride(TranscriptionProvider provider) => provider switch
    {
        TranscriptionProvider.Gemini => NonEmpty(TranscribeModelOverride),
        TranscriptionProvider.Parakeet => NonEmpty(ParakeetVariant),
        TranscriptionProvider.Gguf => NonEmpty(GgufModelId),
        _ => ModelOverrides.TryGetValue(provider.StableId(), out var model) ? NonEmpty(model) : null,
    };

    /// <summary>
    /// The URL a typed override names, or null when it is blank or not usable.
    /// The same rule the Settings field enforces (<see cref="GeminiConfig.EndpointOverrideProblem"/>):
    /// the endpoint receives the API key, so only https to a real host qualifies.
    /// </summary>
    public static Uri? UsableEndpointUri(string? raw)
    {
        var trimmed = raw?.Trim();
        if (string.IsNullOrEmpty(trimmed) || GeminiConfig.EndpointOverrideProblem(trimmed) is not null)
        {
            return null;
        }
        return new Uri(trimmed, UriKind.Absolute);
    }

    /// <summary>
    /// The rules a dictation is transcribed under, read once per dictation. A
    /// model override that is not a model name (it is spliced into the request
    /// path) falls back to the shipping model rather than breaking requests.
    /// </summary>
    [JsonIgnore]
    public TranscriptionPolicy TranscriptionPolicy => new(
        new GeminiConfig(
            UsableEndpoint ?? GeminiConfig.DefaultEndpoint,
            ValidModel(TranscribeModelOverride) ?? GeminiConfig.DefaultTranscribeModel,
            ValidModel(CleanupModelOverride) ?? GeminiConfig.DefaultCleanupModel),
        SmartTranscription ? TranscriptionMode.Smart : TranscriptionMode.Verbatim,
        SmartCleanupPass,
        UseLegacyTranscribeEndpoint);

    private static string? ValidModel(string? raw) =>
        NonEmpty(raw) is { } model && GeminiConfig.ModelOverrideProblem(model) is null ? model : null;

    private static string? NonEmpty(string? value)
    {
        var trimmed = value?.Trim();
        return string.IsNullOrEmpty(trimmed) ? null : trimmed;
    }
}
