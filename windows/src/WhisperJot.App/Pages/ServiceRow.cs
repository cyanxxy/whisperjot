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

using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;
using WhisperJot.Core.Settings;

namespace WhisperJot.App.Pages;

/// <summary>One transcription service as its card shows it. Generic symbols, never the vendors' logos (trademarks).</summary>
public sealed partial class ServiceRow : INotifyPropertyChanged
{
    private bool _ready;

    internal ServiceRow(TranscriptionProvider service)
    {
        Service = service;
        Name = service.DisplayName();
        Place = (service.RunsOnThisPc(), service.SupportsSmart()) switch
        {
            (true, _) => "On this PC",
            (false, true) => "Cloud · Smart",
            _ => "Cloud",
        };
        // Segoe Fluent Icons.
        (Glyph, var tile) = service switch
        {
            TranscriptionProvider.Gemini => ("", "JotTileGemini"),
            TranscriptionProvider.Meta => ("", "JotTileMeta"),
            TranscriptionProvider.Microsoft => ("", "JotTileMicrosoft"),
            TranscriptionProvider.ElevenLabs => ("", "JotTileElevenLabs"),
            TranscriptionProvider.OpenAI => ("", "JotTileOpenAI"),
            TranscriptionProvider.Xai => ("", "JotTileXai"),
            TranscriptionProvider.OpenRouter => ("", "JotTileOpenRouter"),
            _ => ("", "JotTileParakeet"),
        };
        Tile = (Brush)Application.Current.Resources[tile];
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    internal TranscriptionProvider Service { get; }

    public string Name { get; }

    /// <summary>Where it runs, and whether it has a smart mode.</summary>
    public string Place { get; }

    public string Glyph { get; }

    public Brush Tile { get; }

    public string Model { get; private set; } = "";

    /// <summary>"Ready", or what it is waiting for.</summary>
    public string State { get; private set; } = "";

    public Visibility ReadyVisibility => _ready ? Visibility.Visible : Visibility.Collapsed;

    /// <summary>What a screen reader calls the card.</summary>
    public override string ToString() => $"{Name}, {Model}, {State}";

    internal void Show(string model, string? waitingFor)
    {
        Model = model;
        _ready = waitingFor is null;
        State = waitingFor ?? "Ready";
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(Model)));
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(State)));
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(ReadyVisibility)));
    }
}
