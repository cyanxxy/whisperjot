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
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;
using WhisperJot.App.Controls;
using WhisperJot.Core.History;
using WhisperJot.Core.Secrets;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription;
using WhisperJot.Platform.Windows;

namespace WhisperJot.App.Pages;

/// <summary>Which service transcribes, and what it needs: a key or a resource for a cloud one, a download for a model on this PC.</summary>
[System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1001:Types that own disposable fields should be disposable",
    Justification = "OnClosed cancels and disposes them when the window closes.")]
public sealed partial class TranscriptionPage : UserControl, IWindowPage
{
    private readonly WhisperJotServices _services;
    private readonly List<ServiceRow> _rows;
    private readonly CancellationTokenSource _closing = new();
    /// <summary>The key checks running, one to a service at most.</summary>
    private readonly Dictionary<TranscriptionProvider, CancellationTokenSource> _keyChecks = [];
    /// <summary>What the last check or removal said, per service: it must still be there when the user comes back to it.</summary>
    private readonly Dictionary<TranscriptionProvider, (string Message, InfoBarSeverity Severity)> _keyNotes = [];
    private readonly nint _window;
    private bool _shownHasKey;
    private Task<IReadOnlyList<OpenRouterModel>>? _openRouterCatalogLoad;
    private List<OpenRouterModel> _openRouterEntries = [];
    /// <summary>The service whose setup is on screen.</summary>
    private TranscriptionProvider? _shown;
    private bool _loading;
    private bool _fillingOpenRouterPicker;

    /// <param name="services">The app's services.</param>
    /// <param name="window">The window the file picker opens over.</param>
    public TranscriptionPage(WhisperJotServices services, nint window)
    {
        InitializeComponent();
        _services = services;
        _window = window;
        _rows = services.Transcription.Providers
            .Where(service => !service.RunsOnThisPc())
            .Select(service => new ServiceRow(service))
            .ToList();
        _loading = true;
        ServicePicker.ItemsSource = _rows;
        SpokenList.ItemsSource = _languages;
        FillLocalPickers();
        _loading = false;
        StartBar.IsOpen = !services.Settings.Current.HasCompletedOnboarding && !IsReady();
        Refresh();
        _services.Settings.Changed += OnSettingsChanged;
        _services.Secrets.Changed += OnSecretsChanged;
        _services.LocalModelChanged += OnLocalModelChanged;
        _services.LocalEngineChanged += OnLocalEngineChanged;
        _services.ModelDownloads.Changed += OnDownloadChanged;
    }

    void IWindowPage.OnShown() => Refresh();

    void IWindowPage.OnClosed()
    {
        _services.Settings.Changed -= OnSettingsChanged;
        _services.Secrets.Changed -= OnSecretsChanged;
        _services.LocalModelChanged -= OnLocalModelChanged;
        _services.LocalEngineChanged -= OnLocalEngineChanged;
        _services.ModelDownloads.Changed -= OnDownloadChanged;
        // A name typed and not left is still what the user typed.
        SaveAzureResource();
        // Model downloads go on without the window. What stops here is what
        // only the window was waiting for: a key check, a file being copied in.
        _closing.Cancel();
        _closing.Dispose();
    }

    private bool IsReady()
    {
        try
        {
            return _services.IsServiceReady(Service);
        }
        catch (Win32Exception)
        {
            return true; // unreadable, not missing
        }
    }

    private TranscriptionProvider Service => _services.Settings.Current.TranscriptionProvider;

    private void OnSettingsChanged(object? sender, SettingsChangedEventArgs e) => DispatcherQueue.TryEnqueue(RefreshIfOpen);

    /// <summary>On the UI thread this runs at once: a removed key's check must not get to save before it is called off.</summary>
    private void OnSecretsChanged(object? sender, SecretChangedEventArgs e)
    {
        if (DispatcherQueue.HasThreadAccess)
        {
            SecretChanged(e.Account);
        }
        else
        {
            DispatcherQueue.TryEnqueue(() => SecretChanged(e.Account));
        }
    }

    private void SecretChanged(SecretAccount account)
    {
        if (_closing.IsCancellationRequested)
        {
            return;
        }
        if (!_services.HasKeyOrUnknown(account))
        {
            foreach (var row in _rows.Where(row => row.Service.SecretAccount() == account))
            {
                // Removed: a check still running must not bring one back, and what was said of it is over.
                if (_keyChecks.TryGetValue(row.Service, out var check))
                {
                    check.Cancel();
                }
                _keyNotes.Remove(row.Service);
            }
        }
        Refresh();
    }

    private void OnLocalModelChanged(object? sender, EventArgs e) => DispatcherQueue.TryEnqueue(RefreshIfOpen);

    private void RefreshIfOpen()
    {
        if (!_closing.IsCancellationRequested)
        {
            Refresh();
        }
    }

    /// <summary>Every card's state, and the chosen service's setup.</summary>
    private void Refresh()
    {
        foreach (var row in _rows)
        {
            row.Show(ModelOf(row.Service), WaitingFor(row.Service));
        }
        var service = Service;
        var index = _rows.FindIndex(row => row.Service == service);
        _loading = true;
        ServicePicker.SelectedIndex = index;
        _loading = false;
        ShowLanguages();
        ShowLocal();
        StartBar.IsOpen &= !IsReady();
        // A service this build cannot run (a local model without its engine) is said
        // to be missing, not shown as if another one were chosen.
        var missing = service.RunsOnThisPc() && !WhisperJotServices.HasLocalEngine;
        MissingBar.IsOpen = missing;
        MissingBar.Message = missing
            ? $"{_services.ServiceName} can't run in this build. Choose a cloud service to dictate; what you said meanwhile is in History."
            : "";
        ShowSetup(service, index >= 0);
    }

    private string ModelOf(TranscriptionProvider service) => service == TranscriptionProvider.OpenRouter
        ? OpenRouterApi.ResolveModel(_services.Settings.Current.ModelOverride(service))
        : _services.Settings.Current.ModelOverride(service) ?? service.ModelName();

    /// <summary>What a service still needs, or null when it can transcribe.</summary>
    private string? WaitingFor(TranscriptionProvider service)
    {
        if (service.SecretAccount() is not { } account)
        {
            return null;
        }
        if (!_services.HasKeyOrUnknown(account))
        {
            return "Needs a key";
        }
        return service == TranscriptionProvider.Microsoft
            && MicrosoftApi.ResourceNameProblem(_services.Settings.Current.MicrosoftResource) is not null
                ? "Needs its resource"
                : null;
    }

    private void ShowSetup(TranscriptionProvider service, bool offered)
    {
        var name = service.DisplayName();
        var account = service.SecretAccount();
        var hasKey = account is { } stored && _services.HasKeyOrUnknown(stored);
        SetupHeading.Text = $"{name} setup";
        SetupHeading.Visibility = Shown(offered);
        AzurePanel.Visibility = Shown(offered && service == TranscriptionProvider.Microsoft);
        OpenRouterPanel.Visibility = Shown(offered && service == TranscriptionProvider.OpenRouter);
        KeyPanel.Visibility = Shown(offered && account is not null);
        KeyBox.Header = $"{name} API key";
        KeyBox.PlaceholderText = hasKey ? "A key is saved; paste a new one to replace it" : $"Paste your {name} API key";
        RemoveKeyButton.IsEnabled = hasKey;
        var checking = _keyChecks.ContainsKey(service);
        SaveKeyButton.IsEnabled = !checking;
        KeyProgress.IsActive = checking;
        if (_shown != service)
        {
            // Another service's fields: nothing typed or said for the last one belongs here.
            _shown = service;
            KeyBox.Password = "";
            KeyPageLink.NavigateUri = service.KeyPage();
            AzureResourceBox.Text = _services.Settings.Current.MicrosoftResource;
            _shownHasKey = hasKey;
            ShowKeyNote(service, hasKey);
        }
        else if (_shownHasKey != hasKey)
        {
            _shownHasKey = hasKey;
            ShowKeyNote(service, hasKey);
        }
        if (service == TranscriptionProvider.OpenRouter)
        {
            ShowOpenRouterModels();
        }
    }

    private static Visibility Shown(bool shown) => shown ? Visibility.Visible : Visibility.Collapsed;

    /// <summary>Remembers what happened to a service's key, and shows it now if that service is on screen.</summary>
    private void Note(TranscriptionProvider service, string message, InfoBarSeverity severity)
    {
        _keyNotes[service] = (message, severity);
        if (_shown == service && !_closing.IsCancellationRequested)
        {
            ShowKeyNote(service, _shownHasKey);
        }
    }

    private void ShowKeyNote(TranscriptionProvider service, bool hasKey)
    {
        if (_keyNotes.TryGetValue(service, out var note))
        {
            Dialogs.Say(KeyBar, note.Message, note.Severity);
            return;
        }
        Dialogs.Say(
            KeyBar,
            hasKey ? $"Your {service.DisplayName()} key is saved in Windows Credential Manager." : "",
            InfoBarSeverity.Informational);
    }

    private void OnKeyBarClosed(InfoBar sender, InfoBarClosedEventArgs args)
    {
        if (args.Reason == InfoBarCloseReason.CloseButton && _shown is { } service)
        {
            _keyNotes.Remove(service); // read and put away
        }
    }

    private void OnServiceChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_loading && ServicePicker.SelectedItem is ServiceRow row && row.Service != Service)
        {
            SaveAzureResource();
            _services.Settings.Update(s => s with { TranscriptionProvider = row.Service });
            Refresh();
        }
    }

    private void OnServicesLoaded(object sender, RoutedEventArgs e) => FitCards(ServicePicker.ActualWidth);

    private void OnServicesSizeChanged(object sender, SizeChangedEventArgs e) => FitCards(e.NewSize.Width);

    /// <summary>Two cards to a row, or one when two would not fit their text.</summary>
    private void FitCards(double width)
    {
        if (ServicePicker.ItemsPanelRoot is ItemsWrapGrid panel && width > 0)
        {
            var columns = width >= 2 * (double)Application.Current.Resources["JotServiceCardMinWidth"] ? 2 : 1;
            panel.ItemWidth = Math.Floor(width / columns);
        }
    }

    // Microsoft

    private void OnAzureResourceTyped(object sender, TextChangedEventArgs e)
    {
        var typed = AzureResourceBox.Text;
        var problem = typed.Trim().Length > 0 ? MicrosoftApi.ResourceNameProblem(typed) : null;
        AzureProblem.Text = problem ?? "";
        AzureProblem.Visibility = Shown(problem is not null);
    }

    private void OnAzureResourceChanged(object sender, RoutedEventArgs e) => SaveAzureResource();

    /// <summary>Saves the resource name, if it is one: it becomes the host that receives the key.</summary>
    private void SaveAzureResource()
    {
        var resource = AzureResourceBox.Text.Trim();
        if (_shown == TranscriptionProvider.Microsoft
            && resource != _services.Settings.Current.MicrosoftResource
            && (resource.Length == 0 || MicrosoftApi.ResourceNameProblem(resource) is null))
        {
            _services.Settings.Update(s => s with { MicrosoftResource = resource });
        }
    }

    // OpenRouter

    /// <summary>
    /// Fills the OpenRouter model picker. The catalog is read once per window,
    /// since it changes as vendors join, and every refresh while it loads waits
    /// on that one read; a read that came back empty is tried again on the next
    /// refresh. A pinned model the catalog does not list stays shown as the
    /// selection.
    /// </summary>
    private async void ShowOpenRouterModels()
    {
        if (_openRouterCatalogLoad is not { IsCompletedSuccessfully: true })
        {
            OpenRouterModelPicker.IsEnabled = false;
            OpenRouterModelNote.Text = "";
        }
        _openRouterCatalogLoad ??= _services.OpenRouterModelsAsync(_closing.Token);
        IReadOnlyList<OpenRouterModel> catalog;
        try
        {
            catalog = await _openRouterCatalogLoad;
        }
        catch (OperationCanceledException)
        {
            return; // the window closed while the list loaded
        }
        if (catalog.Count == 0)
        {
            _openRouterCatalogLoad = null;
        }

        var current = OpenRouterApi.ResolveModel(_services.Settings.Current.ModelOverride(TranscriptionProvider.OpenRouter));
        var entries = catalog.ToList();
        if (entries.Count > 0 && !entries.Exists(m => m.Id == current))
        {
            entries.Add(new OpenRouterModel(current, current));
        }
        _fillingOpenRouterPicker = true;
        try
        {
            // Replacing the list would close it while the user is choosing from it.
            if (!entries.SequenceEqual(_openRouterEntries))
            {
                _openRouterEntries = entries;
                OpenRouterModelPicker.ItemsSource = entries.Select(m => m.Name).ToList();
            }
            OpenRouterModelPicker.SelectedIndex = entries.FindIndex(m => m.Id == current);
        }
        finally
        {
            _fillingOpenRouterPicker = false;
        }
        OpenRouterModelPicker.IsEnabled = entries.Count > 0;
        OpenRouterModelPicker.PlaceholderText = entries.Count > 0 ? "Choose a model" : "Model list unavailable";
        OpenRouterModelNote.Text = entries.Count > 0
            ? $"{catalog.Count} models. Any other OpenRouter model can be typed in Advanced."
            : "No OpenRouter models to offer right now — you can type one in Advanced.";
    }

    private void OnOpenRouterModelChanged(object sender, SelectionChangedEventArgs e)
    {
        var index = OpenRouterModelPicker.SelectedIndex;
        if (_fillingOpenRouterPicker || index < 0 || index >= _openRouterEntries.Count)
        {
            return;
        }
        var chosen = _openRouterEntries[index].Id;
        _services.Settings.SetModelOverride(TranscriptionProvider.OpenRouter, chosen == OpenRouterApi.DefaultModel ? null : chosen);
    }

    // The key

    private void OnKeyBoxKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter && SaveKeyButton.IsEnabled)
        {
            e.Handled = true;
            SaveKey();
        }
    }

    private void OnSaveKey(object sender, RoutedEventArgs e) => SaveKey();

    /// <summary>
    /// Only commit a result for the credential and destination still on screen.
    /// </summary>
    private async void SaveKey()
    {
        var typed = KeyBox.Password;
        var key = ApiKeyText.Clean(typed);
        var service = Service;
        if (_shown != service || service.SecretAccount() is not { } account)
        {
            Refresh(); // A pending settings notification changed the destination.
            return;
        }
        if (ApiKeyText.Problem(key) is { } unusable)
        {
            Note(service, unusable, InfoBarSeverity.Warning);
            return;
        }
        if (service == TranscriptionProvider.Microsoft && MicrosoftApi.ResourceNameProblem(AzureResourceBox.Text) is { } problem)
        {
            // The check would go to the resource saved before, not the one on screen.
            Note(service, problem, InfoBarSeverity.Error);
            return;
        }
        SaveAzureResource();
        var selection = _services.CaptureSelection();
        var removal = _services.KeyRemovalGeneration;
        bool IsCurrent() => _shown == service && Service == service && selection.Provider == service
            && removal == _services.KeyRemovalGeneration
            && KeyBox.Password == typed && selection.IsAuthorized()
            && (service != TranscriptionProvider.Microsoft
                || string.Equals(AzureResourceBox.Text.Trim(), selection.MicrosoftResource, StringComparison.OrdinalIgnoreCase))
            && (service != TranscriptionProvider.Gemini
                || selection.Policy.Gemini == _services.Settings.Current.TranscriptionPolicy.Gemini);
        const string Changed = "The key or settings changed while checking. Check again to save.";
        using var check = CancellationTokenSource.CreateLinkedTokenSource(_closing.Token);
        if (!_keyChecks.TryAdd(service, check))
        {
            return; // already checking one
        }
        Note(service, $"Checking with {service.DisplayName()}…", InfoBarSeverity.Informational);
        Refresh();
        try
        {
            if (!IsCurrent())
            {
                Note(service, Changed, InfoBarSeverity.Warning);
                return;
            }
            var result = await _services.CheckKeyAsync(service, key, check.Token);
            if (check.IsCancellationRequested)
            {
                return; // the key was removed meanwhile
            }
            if (!IsCurrent())
            {
                Note(service, Changed, InfoBarSeverity.Warning);
                return;
            }
            if (result is KeyCheck.Rejected)
            {
                // A service or gateway can echo the submitted key in its error.
                Note(service, $"{service.DisplayName()} rejected this key. Check the key and service settings.", InfoBarSeverity.Error);
                return;
            }
            _services.Secrets.Save(account, key);
            if (result is KeyCheck.Unreachable)
            {
                Note(
                    service,
                    $"Saved. {service.DisplayName()} couldn't be reached to check it; it will be used next time you dictate.",
                    InfoBarSeverity.Warning);
            }
            else
            {
                Note(service, "Saved and working.", InfoBarSeverity.Success);
            }
            if (_shown == service && KeyBox.Password == typed)
            {
                KeyBox.Password = "";
            }
            // A key change unblocks rows waiting on an auth wall.
            _services.RetryQueue.RequestDrain(DrainTrigger.ApiKeyChanged);
        }
        catch (OperationCanceledException)
        {
            // The window closed mid-check, or the key was removed.
        }
        catch (Exception ex) when (ex is Win32Exception or ArgumentException or NotSupportedException)
        {
            Note(service, "The key could not be saved. Check the key and Windows Credential Manager.", InfoBarSeverity.Error);
        }
        finally
        {
            _keyChecks.Remove(service);
            RefreshIfOpen();
        }
    }

    private async void OnRemoveKey(object sender, RoutedEventArgs e)
    {
        var service = Service;
        if (service.SecretAccount() is not { } account
            || !await Dialogs.ConfirmAsync(
                XamlRoot, $"Remove your {service.DisplayName()} key?",
                "It is removed from Windows Credential Manager. Dictations wait in History until there is a key again.", "Remove key"))
        {
            return;
        }
        try
        {
            _services.Secrets.Delete(account);
            Note(service, "Key removed.", InfoBarSeverity.Informational);
        }
        catch (Win32Exception)
        {
            Note(service, "The key could not be removed from Windows Credential Manager.", InfoBarSeverity.Error);
        }
    }
}
