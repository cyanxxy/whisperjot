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

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using WhisperJot.Core.Secrets;
using WhisperJot.Core.Settings;
using WhisperJot.Platform.Windows;

namespace WhisperJot.App.Pages;

/// <summary>What the pill does while dictating, and how the words are tidied.</summary>
[System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1001:Types that own disposable fields should be disposable",
    Justification = "OnClosed cancels and disposes it when the window closes.")]
public sealed partial class DictationPage : UserControl, IWindowPage
{
    private readonly WhisperJotServices _services;
    private readonly CancellationTokenSource _closing = new();
    private bool _loading;

    public DictationPage(WhisperJotServices services)
    {
        InitializeComponent();
        _services = services;
        Show();
        _services.Settings.Changed += OnSettingsChanged;
        _services.Secrets.Changed += OnSecretsChanged;
        _services.LocalModelChanged += OnLocalModelChanged;
    }

    void IWindowPage.OnShown() => Show();

    void IWindowPage.OnClosed()
    {
        _services.Settings.Changed -= OnSettingsChanged;
        _services.Secrets.Changed -= OnSecretsChanged;
        _services.LocalModelChanged -= OnLocalModelChanged;
        _closing.Cancel();
        _closing.Dispose();
    }

    /// <summary>
    /// Settings also change away from here: the tone pass turns itself off when
    /// its answers cannot be trusted, and a switch still showing it on would
    /// promise something that no longer happens.
    /// </summary>
    private void OnSettingsChanged(object? sender, SettingsChangedEventArgs e) => DispatcherQueue.TryEnqueue(Show);

    private void OnSecretsChanged(object? sender, SecretChangedEventArgs e) => DispatcherQueue.TryEnqueue(Show);

    /// <summary>The detector comes with the first model.</summary>
    private void OnLocalModelChanged(object? sender, EventArgs e) => DispatcherQueue.TryEnqueue(Show);

    private void Show()
    {
        var settings = _services.Settings.Current;
        var service = settings.TranscriptionProvider;
        // The previous endpoint is word for word, so on it the switch would do nothing.
        var legacy = service == TranscriptionProvider.Gemini && settings.UseLegacyTranscribeEndpoint;
        var smartAvailable = service.SupportsSmart() && !legacy;
        // The tone pass needs a Gemini key, whichever service transcribes.
        var toneAvailable = _services.HasKeyOrUnknown(SecretAccount.Gemini);
        _loading = true;
        SoundsToggle.IsOn = settings.SoundsEnabled;
        RestingToggle.IsOn = settings.ShowIdleIndicator;
        LearnToggle.IsOn = settings.LearnFromEdits;
        NoiseToggle.IsOn = settings.ExperimentalNoiseHandling;
        GateToggle.IsEnabled = _services.HasSpeechDetector;
        GateToggle.IsOn = _services.HasSpeechDetector && settings.SpeechGate;
        // What does nothing shows as off, not as a greyed-out on; the choice is kept for later.
        SmartToggle.IsEnabled = smartAvailable;
        SmartToggle.IsOn = smartAvailable && settings.SmartTranscription;
        ToneToggle.IsEnabled = toneAvailable;
        ToneToggle.IsOn = toneAvailable && settings.SmartCleanupPass;
        _loading = false;
        DetectorButton.Visibility = WhisperJotServices.HasLocalEngine && !_services.HasSpeechDetector ? Visibility.Visible : Visibility.Collapsed;
        GateCard.Description = (WhisperJotServices.HasLocalEngine, _services.HasSpeechDetector) switch
        {
            (false, _) => "Not in this build: it needs the on-device engine.",
            (_, false) => "Listens on this PC for whether anyone spoke, so no service invents words for silence. Needs a small download from huggingface.co, once. When it is here the switch is on, and you can turn it off.",
            _ => "Listens on this PC, and drops a recording with nobody in it: every model invents words for silence. Turn it off if a dictation of yours is ever dropped.",
        };
        SmartCard.Description = (smartAvailable, legacy) switch
        {
            (true, _) => "Removes filler words and applies self-corrections (\"at 2 — actually 3\") as it transcribes. When off, you get your words exactly as spoken.",
            (_, true) => "Off while the previous transcription endpoint is on in Advanced: it transcribes word for word.",
            _ => $"{service.DisplayName()} transcribes word for word: it has no Smart transcription.",
        };
        ToneCard.Description = toneAvailable
            ? "A second pass with Gemini, so email reads like email and chat like chat. Adds about half a second and sends the transcript text once more."
            : "Needs a Gemini key: add one in Transcription. It works with every service.";
    }

    private void OnSoundsToggled(object sender, RoutedEventArgs e) => Update(s => s with { SoundsEnabled = SoundsToggle.IsOn });

    private void OnRestingToggled(object sender, RoutedEventArgs e) => Update(s => s with { ShowIdleIndicator = RestingToggle.IsOn });

    private void OnSmartToggled(object sender, RoutedEventArgs e) => Update(s => s with { SmartTranscription = SmartToggle.IsOn });

    private void OnLearnToggled(object sender, RoutedEventArgs e) => Update(s => s with { LearnFromEdits = LearnToggle.IsOn });

    private void OnNoiseToggled(object sender, RoutedEventArgs e) => Update(s => s with { ExperimentalNoiseHandling = NoiseToggle.IsOn });

    private void OnGateToggled(object sender, RoutedEventArgs e) => Update(s => s with { SpeechGate = GateToggle.IsOn });

    private async void OnDownloadDetector(object sender, RoutedEventArgs e)
    {
        DetectorButton.IsEnabled = false;
        try
        {
            var here = await _services.DownloadSpeechDetectorAsync(_closing.Token);
            Show();
            if (!here)
            {
                GateCard.Description = "It couldn't be downloaded. Check your connection and try again.";
            }
        }
        catch (OperationCanceledException)
        {
            // The window closed; what arrived is kept.
        }
        finally
        {
            DetectorButton.IsEnabled = true;
        }
    }

    private void OnToneToggled(object sender, RoutedEventArgs e)
    {
        if (!_loading)
        {
            _services.Settings.SetSmartCleanupPass(ToneToggle.IsOn);
        }
    }

    private void Update(Func<SettingsSnapshot, SettingsSnapshot> change)
    {
        if (!_loading)
        {
            _services.Settings.Update(change);
        }
    }
}
