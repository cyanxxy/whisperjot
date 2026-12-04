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

using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Storage.Pickers;
using WhisperJot.App.Controls;
using WhisperJot.Core.Presentation;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription.Gguf;
using WhisperJot.Platform.Windows;

namespace WhisperJot.App.Pages;

/// <summary>The models that run on this PC: choosing, downloading, importing, and where they run.</summary>
public sealed partial class TranscriptionPage
{
    private static readonly (GgufDevice Device, string Label)[] Devices =
        [(GgufDevice.Auto, "Automatic"), (GgufDevice.Gpu, "GPU"), (GgufDevice.Cpu, "CPU")];

    private static readonly (int Minutes, string Label)[] IdleChoices =
        [(0, "Always"), (5, "5 minutes after use"), (15, "15 minutes after use"), (60, "An hour after use")];

    private readonly ObservableCollection<LocalModelRow> _models = new();
    private readonly Dictionary<string, LocalModelRow> _modelRows = new(StringComparer.Ordinal);
    private readonly List<int> _idleMinutes = IdleChoices.Select(choice => choice.Minutes).ToList();

    private void FillLocalPickers()
    {
        LocalPicker.ItemsSource = _models;
        LanguagePicker.Items.Add($"Windows' language ({DictationLanguages.Name(DictationLanguages.Resolve("", DictationLanguages.System()))})");
        foreach (var language in DictationLanguages.All)
        {
            LanguagePicker.Items.Add(language.Name);
        }
        foreach (var (_, label) in Devices)
        {
            DevicePicker.Items.Add(label);
        }
        foreach (var (_, label) in IdleChoices)
        {
            IdlePicker.Items.Add(label);
        }
    }

    private void OnLocalEngineChanged(object? sender, EventArgs e) => DispatcherQueue.TryEnqueue(RefreshIfOpen);

    private void ShowLocal()
    {
        NoEngineBar.IsOpen = !WhisperJotServices.HasLocalEngine;
        LocalPanel.Visibility = Shown(WhisperJotServices.HasLocalEngine);
        if (!WhisperJotServices.HasLocalEngine)
        {
            return;
        }
        var settings = _services.Settings.Current;
        var chosen = _services.ChosenLocalModel(Service);
        var rows = new List<LocalModelRow>();
        foreach (var (model, badge) in LocalModelAdvice.Picker(_services.DictationLanguage, _services.Imported))
        {
            var row = RowOf(model);
            row.Show(badge, _services.IsInstalled(model), _services.ModelDownloads.IsRunning(model.Id), model.Id == chosen?.Id);
            rows.Add(row);
        }
        _loading = true;
        // Another language reorders the list: its rows slide into place.
        RowSync.Apply(_models, rows, row => row.Id, ReferenceEquals);
        LocalPicker.SelectedItem = chosen is null ? null : rows.FirstOrDefault(row => row.Id == chosen.Id);
        LanguagePicker.SelectedIndex = 1 + IndexOfLanguage(settings.DictationLanguage);
        DevicePicker.SelectedIndex = Array.FindIndex(Devices, choice => choice.Device == settings.LocalDevice);
        ShowIdle(settings.LocalModelIdleMinutes);
        _loading = false;
        EngineCard.Description = EngineDescription(_services.LocalEngine);
    }

    private static string EngineDescription(LocalEngineStatus engine)
    {
        var where = engine is { Model: { } model, Device: { } device }
            ? $"{model} is running on {device}."
            : WhisperJotServices.HasVulkan
                ? "Automatic uses your graphics card through Vulkan, unless the processor is faster."
                : "This build has no Vulkan support: models run on the processor.";
        return engine.Note is { } note ? $"{where} {note}" : where;
    }

    /// <summary>-1 for Windows' own, which is listed first.</summary>
    private static int IndexOfLanguage(string code)
    {
        for (var i = 0; i < DictationLanguages.All.Count; i++)
        {
            if (DictationLanguages.All[i].Code == code)
            {
                return i;
            }
        }
        return -1;
    }

    /// <summary>A number of minutes not on the list (an edited settings file) is shown as itself.</summary>
    private void ShowIdle(int minutes)
    {
        if (!_idleMinutes.Contains(minutes))
        {
            _idleMinutes.Add(minutes);
            IdlePicker.Items.Add($"{minutes} minutes after use");
        }
        IdlePicker.SelectedIndex = _idleMinutes.IndexOf(minutes);
    }

    /// <summary>One row per model for as long as the window is open: a download's progress outlives a refresh.</summary>
    private LocalModelRow RowOf(GgufModel model)
    {
        if (!_modelRows.TryGetValue(model.Id, out var row))
        {
            row = new LocalModelRow(model);
            _modelRows[model.Id] = row;
            // The window may open over a download already running, or one that ended while it was closed.
            var downloads = _services.ModelDownloads;
            if (downloads.IsRunning(model.Id))
            {
                row.ShowProgress(downloads.Progress(model.Id));
            }
            row.Say(DownloadNote(downloads.Failure(model.Id)));
        }
        return row;
    }

    /// <summary>How a download ended, when that needs saying.</summary>
    private static string DownloadNote(Exception? failure) => failure switch
    {
        null => "",
        OperationCanceledException => "Download paused. What arrived is kept; download again to carry on.",
        _ => failure.Message,
    };

    /// <summary>A download started, moved on or ended. The tracker raises this on the UI thread.</summary>
    private void OnDownloadChanged(object? sender, ModelDownloadChangedEventArgs e)
    {
        if (_closing.IsCancellationRequested || !_modelRows.TryGetValue(e.Id, out var row))
        {
            return;
        }
        var downloads = _services.ModelDownloads;
        if (downloads.IsRunning(e.Id))
        {
            row.ShowProgress(downloads.Progress(e.Id));
            return;
        }
        row.Say(DownloadNote(downloads.Failure(e.Id)));
        Refresh();
    }

    private LocalModelRow? ModelFor(object sender) =>
        (sender as FrameworkElement)?.Tag is string id && _modelRows.TryGetValue(id, out var row) ? row : null;

    private void OnLocalChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_loading && LocalPicker.SelectedItem is LocalModelRow row && row.Id != _services.ChosenLocalModel(Service)?.Id)
        {
            SaveAzureResource();
            _services.Settings.Update(s => LocalModels.Choose(s, row.Model));
            Refresh();
        }
    }

    private void OnLanguageChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_loading && LanguagePicker.SelectedIndex >= 0)
        {
            var code = LanguagePicker.SelectedIndex == 0 ? "" : DictationLanguages.All[LanguagePicker.SelectedIndex - 1].Code;
            _services.Settings.Update(s => s with { DictationLanguage = code });
        }
    }

    private async void OnDeviceChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_loading || DevicePicker.SelectedIndex < 0)
        {
            return;
        }
        var device = Devices[DevicePicker.SelectedIndex].Device;
        _services.Settings.Update(s => s with { LocalDevice = device });
        if (device != GgufDevice.Gpu)
        {
            return;
        }
        try
        {
            // Asking for the GPU is asking to try it again, whatever was remembered about it.
            await _services.RetryGpuAsync(_closing.Token);
        }
        catch (OperationCanceledException)
        {
            // The window closed while a transcription was finishing; the next choice asks again.
        }
    }

    private void OnIdleChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_loading && IdlePicker.SelectedIndex >= 0)
        {
            var minutes = _idleMinutes[IdlePicker.SelectedIndex];
            _services.Settings.Update(s => s with { LocalModelIdleMinutes = minutes });
        }
    }

    /// <summary>
    /// Starts a model's download, or stops the one running. The download belongs
    /// to the app, not to this window: closing the window used to stop it without
    /// a word, and the window came back offering to start it again.
    /// </summary>
    private void OnDownload(object sender, RoutedEventArgs e)
    {
        if (ModelFor(sender) is not { } row)
        {
            return;
        }
        var downloads = _services.ModelDownloads;
        if (downloads.IsRunning(row.Id))
        {
            downloads.Cancel(row.Id);
            return;
        }
        if (!IsReady())
        {
            // Nothing else can transcribe yet, so this download is the choice.
            _services.Settings.Update(s => LocalModels.Choose(s, row.Model));
        }
        var services = _services;
        var model = row.Model;
        row.Say("");
        downloads.Start(row.Id, (progress, stop) => services.DownloadAsync(model, progress, stop));
        Refresh();
    }

    private async void OnRemoveModel(object sender, RoutedEventArgs e)
    {
        if (ModelFor(sender) is not { } row
            || !await Dialogs.ConfirmAsync(
                XamlRoot,
                $"Remove {row.Name} from this PC?",
                row.Model.IsImported
                    ? "The app's copy is deleted; your original file stays. Your dictations stay too."
                    : $"It can be downloaded again ({LocalModels.SizeLabel(row.Model)}). Your dictations stay.",
                "Remove"))
        {
            return;
        }
        try
        {
            row.Say("");
            await _services.RemoveAsync(row.Model, _closing.Token);
            if (row.Model.IsImported)
            {
                _modelRows.Remove(row.Id);
            }
        }
        catch (OperationCanceledException)
        {
            // The window closed while the model was being let go.
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            row.Say($"It could not be removed: {ex.Message}");
        }
        RefreshIfOpen();
    }

    private async void OnImport(object sender, RoutedEventArgs e)
    {
        var picker = new FileOpenPicker();
        WinRT.Interop.InitializeWithWindow.Initialize(picker, _window);
        picker.FileTypeFilter.Add(".gguf");
        try
        {
            if (await picker.PickSingleFileAsync() is not { } file)
            {
                return;
            }
            ImportButton.IsEnabled = false;
            var progress = new Progress<double>(fraction => ImportCard.Description = $"Copying {file.Name}… {fraction:P0}");
            var model = await _services.ImportAsync(file.Path, progress, _closing.Token);
            ImportCard.Description = $"Added {model.DisplayName}. Choose it in the list to use it.";
        }
        catch (OperationCanceledException)
        {
            // The window closed mid-copy, and what was copied is removed.
        }
        catch (GgufInstallException ex)
        {
            ImportCard.Description = ex.Message;
        }
        catch (System.Runtime.InteropServices.COMException ex)
        {
            ImportCard.Description = $"The file picker could not open: {ex.Message}";
        }
        finally
        {
            ImportButton.IsEnabled = true;
        }
    }
}
