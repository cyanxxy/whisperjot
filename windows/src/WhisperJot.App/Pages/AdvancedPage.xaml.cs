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
using WhisperJot.App.Controls;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription;
using WhisperJot.Platform.Windows;

namespace WhisperJot.App.Pages;

/// <summary>The endpoint and model overrides, and the log.</summary>
public sealed partial class AdvancedPage : UserControl, IWindowPage
{
    private readonly SettingsStore _settings;
    private readonly string _logFile;
    /// <summary>The service the last field names, and the model it was filled with.</summary>
    private TranscriptionProvider? _shown;
    private string? _shownModel;
    private bool _loading;

    public AdvancedPage(WhisperJotServices services, string logFile)
    {
        InitializeComponent();
        _settings = services.Settings;
        _logFile = logFile;
        var settings = _settings.Current;
        EndpointBox.Text = settings.EndpointOverride ?? "";
        TranscribeModelBox.Text = settings.TranscribeModelOverride ?? "";
        TranscribeModelBox.PlaceholderText = $"{GeminiConfig.DefaultTranscribeModel} (default)";
        CleanupModelBox.Text = settings.CleanupModelOverride ?? "";
        CleanupModelBox.PlaceholderText = $"{GeminiConfig.DefaultCleanupModel} (default)";
        Show();
        _settings.Changed += OnSettingsChanged;
    }

    void IWindowPage.OnShown() => Show();

    void IWindowPage.OnClosed() => _settings.Changed -= OnSettingsChanged;

    private void OnSettingsChanged(object? sender, SettingsChangedEventArgs e) => DispatcherQueue.TryEnqueue(Show);

    /// <summary>Follows the settings, but never over what the user is typing: the last field is refilled only when its service or model changed elsewhere.</summary>
    private void Show()
    {
        var settings = _settings.Current;
        _loading = true;
        LegacyToggle.IsOn = settings.UseLegacyTranscribeEndpoint;
        _loading = false;

        var service = settings.TranscriptionProvider;
        var model = settings.ModelOverride(service);
        if (service == _shown && model == _shownModel)
        {
            return;
        }
        _shown = service;
        _shownModel = model;
        // Gemini's model has its own field; an on-device model has nothing to pin.
        ServiceModelBox.Visibility = Pins(service) ? Visibility.Visible : Visibility.Collapsed;
        ServiceModelBox.Header = $"{service.DisplayName()} model";
        ServiceModelBox.PlaceholderText = $"{service.ModelName()} (default)";
        ServiceModelBox.Text = model ?? "";
    }

    private static bool Pins(TranscriptionProvider service) =>
        service != TranscriptionProvider.Gemini && !service.RunsOnThisPc();

    private void OnLegacyToggled(object sender, RoutedEventArgs e)
    {
        if (!_loading)
        {
            _settings.Update(s => s with { UseLegacyTranscribeEndpoint = LegacyToggle.IsOn });
        }
    }

    /// <summary>
    /// The endpoint and model fields are applied together, and only when every
    /// one is valid: the endpoint receives the API key, and a model name is
    /// spliced into the request path.
    /// </summary>
    private void OnApply(object sender, RoutedEventArgs e)
    {
        var service = _shown ?? _settings.Current.TranscriptionProvider;
        var endpoint = EndpointBox.Text.Trim();
        var transcribe = TranscribeModelBox.Text.Trim();
        var cleanup = CleanupModelBox.Text.Trim();
        var serviceModel = Pins(service) ? ServiceModelBox.Text.Trim() : "";
        var problem =
            (endpoint.Length > 0 ? GeminiConfig.EndpointOverrideProblem(endpoint) : null)
            ?? (transcribe.Length > 0 ? GeminiConfig.ModelOverrideProblem(transcribe) : null)
            ?? (cleanup.Length > 0 ? GeminiConfig.ModelOverrideProblem(cleanup) : null)
            ?? (serviceModel.Length > 0 ? service.ModelOverrideProblem(serviceModel) : null);
        if (problem is not null)
        {
            Say(problem, InfoBarSeverity.Error);
            return;
        }
        _settings.Update(s => s with
        {
            EndpointOverride = endpoint.Length > 0 ? endpoint : null,
            TranscribeModelOverride = transcribe.Length > 0 ? transcribe : null,
            CleanupModelOverride = cleanup.Length > 0 ? cleanup : null,
        });
        if (Pins(service))
        {
            _settings.SetModelOverride(service, serviceModel);
        }
        Say("Applied. The next dictation uses these.", InfoBarSeverity.Success);
    }

    private void OnOpenLog(object sender, RoutedEventArgs e)
    {
        var target = File.Exists(_logFile) ? _logFile : Path.GetDirectoryName(_logFile) ?? _logFile;
        if (!ShellOpen.TryOpen(target, out var problem))
        {
            Say($"The log could not be opened: {problem}", InfoBarSeverity.Error);
        }
    }

    private void Say(string message, InfoBarSeverity severity)
    {
        ResultBar.Severity = severity;
        ResultBar.Message = message;
        ResultBar.IsOpen = true;
    }
}
