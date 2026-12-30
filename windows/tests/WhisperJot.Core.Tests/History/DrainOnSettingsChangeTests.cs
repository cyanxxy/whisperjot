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

using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.History;
using WhisperJot.Core.Settings;

namespace WhisperJot.Core.Tests.History;

/// <summary>Which settings changes re-send the rows that were waiting for one.</summary>
public sealed class DrainOnSettingsChangeTests : IDisposable
{
    private static readonly SettingsSnapshot Gemini = new();

    private readonly FakeTimeProvider _time = new();
    private readonly List<(DrainTrigger Trigger, TranscriptionProvider To)> _drains = [];
    private readonly HashSet<TranscriptionProvider> _ready = [.. Enum.GetValues<TranscriptionProvider>()];
    private readonly ServiceSwitchDrain _switch;
    private TranscriptionProvider _chosen = TranscriptionProvider.Gemini;

    public DrainOnSettingsChangeTests() =>
        _switch = new ServiceSwitchDrain(() => _chosen, _ready.Contains, t => _drains.Add((t, _chosen)), _time);

    public void Dispose() => _switch.Dispose();

    private void Choose(TranscriptionProvider service)
    {
        _chosen = service;
        _switch.ServiceChanged();
    }

    /// <summary>Arrow keys choose every service they pass; none of those may receive a recording.</summary>
    [Fact]
    public void Services_passed_over_on_the_way_receive_nothing()
    {
        foreach (var service in new[] { TranscriptionProvider.ElevenLabs, TranscriptionProvider.OpenAI, TranscriptionProvider.Parakeet })
        {
            Choose(service);
            _time.Advance(ServiceSwitchDrain.Settle - TimeSpan.FromSeconds(1));
        }
        Assert.Empty(_drains);

        _time.Advance(TimeSpan.FromSeconds(1));

        Assert.Equal([(DrainTrigger.TranscriptionConfigChanged, TranscriptionProvider.Parakeet)], _drains);
    }

    [Fact]
    public void Coming_back_to_the_same_service_re_sends_nothing()
    {
        Choose(TranscriptionProvider.OpenAI);
        Choose(TranscriptionProvider.Gemini);
        _time.Advance(ServiceSwitchDrain.Settle);
        Assert.Empty(_drains);
    }

    [Fact]
    public void A_service_that_cannot_transcribe_yet_re_sends_nothing()
    {
        _ready.Remove(TranscriptionProvider.Parakeet);
        Choose(TranscriptionProvider.Parakeet);
        _time.Advance(ServiceSwitchDrain.Settle);
        Assert.Empty(_drains);
    }

    [Fact]
    public void Each_settled_switch_re_sends_once()
    {
        Choose(TranscriptionProvider.OpenAI);
        _time.Advance(ServiceSwitchDrain.Settle * 3);
        Choose(TranscriptionProvider.Gemini);
        _time.Advance(ServiceSwitchDrain.Settle * 3);
        Assert.Equal(
            [(DrainTrigger.TranscriptionConfigChanged, TranscriptionProvider.OpenAI), (DrainTrigger.TranscriptionConfigChanged, TranscriptionProvider.Gemini)],
            _drains);
    }

    private static DrainTrigger? Change(SettingsSnapshot before, SettingsSnapshot after) =>
        DrainTriggerRules.ForConfigChange(before, after);

    [Fact]
    public void A_new_model_or_endpoint_re_sends_rows_that_failed_on_the_old_one()
    {
        Assert.Equal(DrainTrigger.TranscriptionConfigChanged, Change(Gemini, Gemini with { TranscribeModelOverride = "gemini-4" }));
        Assert.Equal(DrainTrigger.TranscriptionConfigChanged, Change(Gemini, Gemini with { EndpointOverride = "https://example.com" }));
        var azure = Gemini with { TranscriptionProvider = TranscriptionProvider.Microsoft };
        var ready = azure with { MicrosoftResource = "mine" };
        Assert.Equal(DrainTrigger.ApiKeyChanged, Change(azure, ready));
        Assert.Null(Change(ready, azure));
        Assert.Null(Change(ready, azure with { MicrosoftResource = "-invalid" }));
        Assert.Equal(DrainTrigger.ApiKeyChanged, Change(ready, ready with { MicrosoftResource = "other" }));
        Assert.Null(Change(ready, ready));
    }

    /// <summary>Toggles fire this on every flip; none may cost an upload.</summary>
    [Fact]
    public void Anything_the_chosen_service_does_not_read_sends_nothing()
    {
        Assert.Null(Change(Gemini, Gemini with { SoundsEnabled = false, SmartCleanupPass = true, MicrosoftResource = "mine" }));
        Assert.Null(Change(Gemini, Gemini with { ModelOverrides = new Dictionary<string, string> { ["openAI"] = "gpt-5" } }));
        // Half-typed endpoints are not usable ones.
        Assert.Null(Change(Gemini, Gemini with { EndpointOverride = "http://" }));
    }
}
