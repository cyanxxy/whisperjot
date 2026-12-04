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
using WhisperJot.Core.Transcription.Gguf;

namespace WhisperJot.App.Pages;

/// <summary>One model that runs on this PC, as its row shows it.</summary>
public sealed partial class LocalModelRow : INotifyPropertyChanged
{
    internal LocalModelRow(GgufModel model)
    {
        Model = model;
        Id = model.Id;
        Name = model.DisplayName;
        Summary = model.Summary;
        RemoveName = $"Remove {model.DisplayName} from this PC";
        DownloadingName = $"Downloading {model.DisplayName}";
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    internal GgufModel Model { get; }

    public string Id { get; }

    public string Name { get; }

    public string Summary { get; }

    public string RemoveName { get; }

    /// <summary>What a screen reader calls the progress bar.</summary>
    public string DownloadingName { get; }

    public string Badge { get; private set; } = "";

    public Visibility BadgeVisibility => Shown(Badge.Length > 0);

    /// <summary>How its last download ended, when that needs saying.</summary>
    public string Note { get; private set; } = "";

    public Visibility NoteVisibility => Shown(Note.Length > 0);

    public string State { get; private set; } = "";

    public Visibility ReadyVisibility { get; private set; } = Visibility.Collapsed;

    public double Progress { get; private set; }

    public Visibility BusyVisibility { get; private set; } = Visibility.Collapsed;

    public string DownloadLabel { get; private set; } = "";

    public string DownloadName => $"{DownloadLabel} {Name}";

    public Visibility DownloadVisibility { get; private set; } = Visibility.Collapsed;

    public Visibility RemoveVisibility { get; private set; } = Visibility.Collapsed;

    /// <summary>What a screen reader calls the row.</summary>
    public override string ToString() => string.Join(", ", new[] { Name, Badge, State, Summary }.Where(part => part.Length > 0));

    internal void Show(ModelBadge? badge, bool installed, bool downloading, bool inUse)
    {
        Badge = badge?.Label() ?? "";
        State = (downloading, installed, inUse) switch
        {
            (true, _, _) => State,
            (_, true, true) => "In use",
            (_, true, false) => "On this PC",
            (_, false, true) => "Chosen",
            _ => "",
        };
        ReadyVisibility = Shown(installed && !downloading);
        BusyVisibility = Shown(downloading);
        DownloadVisibility = Shown(!installed && !Model.IsImported);
        DownloadLabel = downloading ? "Cancel" : $"Download ({LocalModels.SizeLabel(Model)})";
        RemoveVisibility = Shown(installed && !downloading);
        RaiseAll();
    }

    internal void ShowProgress(double fraction)
    {
        Progress = fraction;
        State = fraction < 1 ? $"{fraction:P0}" : "Checking…";
        Raise(nameof(Progress));
        Raise(nameof(State));
    }

    internal void Say(string note)
    {
        Note = note;
        Raise(nameof(Note));
        Raise(nameof(NoteVisibility));
    }

    private static Visibility Shown(bool shown) => shown ? Visibility.Visible : Visibility.Collapsed;

    private void RaiseAll()
    {
        foreach (var name in new[]
        {
            nameof(Badge), nameof(BadgeVisibility), nameof(State), nameof(ReadyVisibility), nameof(BusyVisibility),
            nameof(DownloadVisibility), nameof(DownloadLabel), nameof(DownloadName), nameof(RemoveVisibility),
        })
        {
            Raise(name);
        }
    }

    private void Raise(string name) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
}
