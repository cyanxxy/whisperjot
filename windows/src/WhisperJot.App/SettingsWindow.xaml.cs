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

using System.Diagnostics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Graphics;
using WhisperJot.Core.History;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Presentation;
using WhisperJot.Core.Secrets;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription;
using WhisperJot.Core.Transcription.Gguf;
using WhisperJot.Platform.Windows;

namespace WhisperJot.App;

/// <summary>Settings, in the macOS app's sections. Every control writes through <see cref="SettingsStore"/>.</summary>
[System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1001:Types that own disposable fields should be disposable",
    Justification = "A Window is released by closing it; Closed cancels and disposes the key check.")]
public sealed partial class SettingsWindow : Window
{
    private static readonly HotkeyKey[] Hotkeys = [.. HotkeyKeyPolicy.All];

    /// <summary>Retention choices, as on macOS: days, with 0 keeping forever and -1 never keeping audio.</summary>
    private static readonly (string Label, int Days)[] Retentions =
    [
        ("Never (turns off Retry)", RetentionPolicy.NeverKeep),
        ("24 hours", 1),
        ("7 days", 7),
        ("30 days", 30),
        ("Forever", RetentionPolicy.KeepForever),
    ];

    private readonly WhisperJotServices _services;
    private readonly TranscriptionProvider[] _providers;
    private readonly LaunchAtSignIn _launchAtSignIn;
    private readonly string _logFile;
    private readonly Dictionary<string, StackPanel> _pages;
    private readonly Action _showDictionary;
    private CancellationTokenSource? _keyCheck;
    /// <summary>The Parakeet download in progress, if any; its button cancels it.</summary>
    private CancellationTokenSource? _download;
    private readonly CancellationTokenSource _closing = new();
    private Task<IReadOnlyList<OpenRouterModel>>? _openRouterCatalogLoad;
    private List<OpenRouterModel> _openRouterEntries = [];
    private bool _fillingOpenRouterPicker;
    private bool _loading;

    public SettingsWindow(WhisperJotServices services, string logFile, Action showDictionary)
    {
        InitializeComponent();
        _showDictionary = showDictionary;
        _services = services;
        _providers = [.. services.Transcription.Providers];
        _launchAtSignIn = new LaunchAtSignIn(services.Identity);
        _logFile = logFile;
        _pages = new Dictionary<string, StackPanel>(StringComparer.OrdinalIgnoreCase)
        {
            ["general"] = GeneralPage,
            ["dictation"] = DictationPage,
            ["transcription"] = TranscriptionPage,
            ["privacy"] = PrivacyPage,
            ["advanced"] = AdvancedPage,
            ["about"] = AboutPage,
        };
        var scale = OverlayWindow.ScaleFor(WinRT.Interop.WindowNative.GetWindowHandle(this));
        AppWindow.Resize(new SizeInt32(
            (int)((double)Application.Current.Resources["JotSettingsWidth"] * scale),
            (int)((double)Application.Current.Resources["JotSettingsHeight"] * scale)));
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico"));
        Title = $"{services.Identity.DisplayName} Settings";
        _services.Settings.Changed += OnSettingsChanged;
        _services.Secrets.Changed += OnSecretsChanged;
        Closed += (_, _) =>
        {
            _services.Settings.Changed -= OnSettingsChanged;
            _services.Secrets.Changed -= OnSecretsChanged;
            _keyCheck?.Cancel();
            _keyCheck?.Dispose();
            // Closing Settings stops the download; the bytes so far are kept for the next try.
            _download?.Cancel();
            _closing.Cancel();
            _closing.Dispose();
        };
        Load();
        ShowPage("general");
    }

    /// <summary>Shows a section by its tag (general, dictation, transcription, privacy, advanced, about), as whisperjot://settings/NAME does.</summary>
    public void ShowPage(string? tag)
    {
        var page = tag is not null && _pages.ContainsKey(tag) ? tag : "general";
        Navigation.SelectedItem = Navigation.MenuItems.OfType<NavigationViewItem>()
            .First(item => string.Equals((string)item.Tag, page, StringComparison.OrdinalIgnoreCase));
    }

    private void OnNavigationChanged(NavigationView sender, NavigationViewSelectionChangedEventArgs args)
    {
        var tag = (args.SelectedItem as NavigationViewItem)?.Tag as string;
        foreach (var (name, panel) in _pages)
        {
            panel.Visibility = string.Equals(name, tag, StringComparison.OrdinalIgnoreCase) ? Visibility.Visible : Visibility.Collapsed;
        }
    }

    private TranscriptionProvider SelectedService =>
        ServicePicker.SelectedIndex >= 0 ? _providers[ServicePicker.SelectedIndex] : TranscriptionProvider.Gemini;

    private void Load()
    {
        _loading = true;
        var settings = _services.Settings.Current;

        SoundsToggle.IsOn = settings.SoundsEnabled;
        RestingToggle.IsOn = settings.ShowIdleIndicator;

        foreach (var key in Hotkeys)
        {
            HotkeyPicker.Items.Add(key.DisplayName());
        }
        HotkeyPicker.SelectedIndex = Math.Max(0, Array.IndexOf(Hotkeys, settings.HotkeyKey));
        HotkeyHelp.Text = settings.HotkeyKey.HowToUse();
        DoubleTapToggle.IsOn = settings.DoubleTapLock;
        NoiseToggle.IsOn = settings.ExperimentalNoiseHandling;
        LearnToggle.IsOn = settings.LearnFromEdits;

        foreach (var service in _providers)
        {
            ServicePicker.Items.Add(service.DisplayName());
        }
        ServicePicker.SelectedIndex = Math.Max(0, Array.IndexOf(_providers, settings.TranscriptionProvider));
        AzureResourceBox.Text = settings.MicrosoftResource;
        SmartToggle.IsOn = settings.SmartTranscription;
        TonePassToggle.IsOn = settings.SmartCleanupPass;

        foreach (var (label, _) in Retentions)
        {
            RetentionPicker.Items.Add(label);
        }
        RetentionPicker.SelectedIndex = Math.Max(0, Array.FindIndex(Retentions, r => r.Days == settings.AudioRetentionDays));

        LegacyToggle.IsOn = settings.UseLegacyTranscribeEndpoint;
        EndpointBox.Text = settings.EndpointOverride ?? "";
        TranscribeModelBox.Text = settings.TranscribeModelOverride ?? "";
        TranscribeModelBox.PlaceholderText = $"{GeminiConfig.DefaultTranscribeModel} (default)";
        CleanupModelBox.Text = settings.CleanupModelOverride ?? "";
        CleanupModelBox.PlaceholderText = $"{GeminiConfig.DefaultCleanupModel} (default)";

        LoadAbout();
        _loading = false;
        RefreshService();
        LoadStartupState();
    }

    private void LoadAbout()
    {
        var identity = _services.Identity;
        AboutName.Text = identity.DisplayName;
        AboutVersion.Text = $"Version {AppVersion()}";
        CreatorLink.Content = identity.Creator ?? "Ammaar Reshi";
        CreatorLink.NavigateUri = identity.Creator is null ? new Uri("https://x.com/ammaar") : identity.CreatorUrl;
        // Apache 2.0 derivative: the original stays credited.
        BasedOnPanel.Visibility = identity.Creator is null ? Visibility.Collapsed : Visibility.Visible;
        if (identity.RepositoryUrl is { } repository)
        {
            // Appended, not resolved: new Uri(base, "issues") would drop the repository's own name.
            var root = repository.AbsoluteUri.TrimEnd('/');
            SourceLink.NavigateUri = repository;
            PrivacyLink.NavigateUri = new Uri($"{root}/blob/main/docs/PRIVACY.md");
            IssuesLink.NavigateUri = new Uri($"{root}/issues");
        }
        AboutLicense.Text = identity.Creator is null
            ? "Open source under the Apache License 2.0. This is not an officially supported Google product."
            : "Open source under the Apache License 2.0.";
    }

    private static string AppVersion()
    {
        if (AppFolders.IsPackaged)
        {
            var version = global::Windows.ApplicationModel.Package.Current.Id.Version;
            return $"{version.Major}.{version.Minor}.{version.Build}";
        }
        return typeof(SettingsWindow).Assembly.GetName().Version?.ToString(3) ?? "?";
    }

    // General

    private async void LoadStartupState()
    {
        try
        {
            var enabled = await _launchAtSignIn.IsEnabledAsync();
            _loading = true;
            StartupToggle.IsOn = enabled;
        }
        catch (Exception e) when (IsStartupFailure(e))
        {
            StartupToggle.IsEnabled = false;
        }
        finally
        {
            _loading = false;
        }
    }

    private async void OnStartupToggled(object sender, RoutedEventArgs e)
    {
        if (_loading)
        {
            return;
        }
        try
        {
            var actual = await _launchAtSignIn.SetAsync(StartupToggle.IsOn);
            if (actual != StartupToggle.IsOn)
            {
                // Turned off in Windows (Task Manager or Settings › Apps › Startup): only there can it be turned back on.
                _loading = true;
                StartupToggle.IsOn = actual;
                _loading = false;
                GeneralStatus.Text = "Windows has this app's startup turned off; turn it on in Settings › Apps › Startup.";
            }
        }
        catch (Exception ex) when (IsStartupFailure(ex))
        {
            GeneralStatus.Text = $"Couldn't change startup: {ex.Message}";
        }
    }

    /// <summary>What StartupTask (packaged) or the Run key (unpackaged) can throw.</summary>
    private static bool IsStartupFailure(Exception e) =>
        e is UnauthorizedAccessException or System.Security.SecurityException or IOException
            or ArgumentException or System.Runtime.InteropServices.COMException;

    private void OnSoundsToggled(object sender, RoutedEventArgs e) => Update(s => s with { SoundsEnabled = SoundsToggle.IsOn });

    private void OnRestingToggled(object sender, RoutedEventArgs e) => Update(s => s with { ShowIdleIndicator = RestingToggle.IsOn });

    // Dictation

    private void OnHotkeyChanged(object sender, SelectionChangedEventArgs e)
    {
        if (HotkeyPicker.SelectedIndex < 0)
        {
            return;
        }
        var key = Hotkeys[HotkeyPicker.SelectedIndex];
        HotkeyHelp.Text = key.HowToUse();
        Update(s => s with { HotkeyKey = key });
    }

    private void OnOpenDictionary(object sender, RoutedEventArgs e) => _showDictionary();

    private void OnDoubleTapToggled(object sender, RoutedEventArgs e) => Update(s => s with { DoubleTapLock = DoubleTapToggle.IsOn });

    private void OnNoiseToggled(object sender, RoutedEventArgs e) => Update(s => s with { ExperimentalNoiseHandling = NoiseToggle.IsOn });

    private void OnLearnToggled(object sender, RoutedEventArgs e) => Update(s => s with { LearnFromEdits = LearnToggle.IsOn });

    // Transcription

    private void OnServiceChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_loading)
        {
            return;
        }
        var service = SelectedService;
        Update(s => s with { TranscriptionProvider = service });
        RefreshService();
    }

    /// <summary>Everything that depends on the chosen service: key state, its fields, its model, what leaves the PC.</summary>
    private void RefreshService()
    {
        var service = SelectedService;
        var name = service.DisplayName();
        var hasKey = service.SecretAccount() is { } account && _services.Secrets.Has(account);
        ServiceModel.Text = service == TranscriptionProvider.OpenRouter
            ? $"Model: {OpenRouterApi.ResolveModel(_services.Settings.Current.ModelOverride(service))}"
            : $"Model: {service.ModelName()}";
        AzurePanel.Visibility = service == TranscriptionProvider.Microsoft ? Visibility.Visible : Visibility.Collapsed;
        OpenRouterPanel.Visibility = service == TranscriptionProvider.OpenRouter ? Visibility.Visible : Visibility.Collapsed;
        if (service == TranscriptionProvider.OpenRouter)
        {
            ShowOpenRouterModels();
        }
        var onThisPc = service.RunsOnThisPc();
        ParakeetPanel.Visibility = service == TranscriptionProvider.Parakeet ? Visibility.Visible : Visibility.Collapsed;
        KeyPanel.Visibility = onThisPc ? Visibility.Collapsed : Visibility.Visible;
        if (service == TranscriptionProvider.Parakeet)
        {
            ShowParakeetState();
        }
        KeyBox.Password = "";
        KeyBox.PlaceholderText = hasKey ? "A key is saved; paste a new one to replace it" : $"Paste your {name} API key";
        RemoveKeyButton.IsEnabled = hasKey;
        KeyStatus.Text = hasKey ? $"Your {name} key is saved in Windows Credential Manager." : "";
        SmartToggle.IsEnabled = service.SupportsSmart();
        // The tone pass needs a Gemini key, whichever service transcribes.
        TonePassToggle.IsEnabled = _services.Secrets.Has(SecretAccount.Gemini);
        RefreshPrivacy();

        // Gemini's model is pinned in its own fields; an on-device model has nothing to pin.
        ServiceModelBox.Visibility = service == TranscriptionProvider.Gemini || onThisPc ? Visibility.Collapsed : Visibility.Visible;
        ServiceModelBox.Header = $"{name} model";
        ServiceModelBox.PlaceholderText = $"{service.ModelName()} (default)";
        ServiceModelBox.Text = _services.Settings.Current.ModelOverride(service) ?? "";
    }

    /// <summary>What leaves the PC, which the service, the tone pass and the Gemini key decide together.</summary>
    private void RefreshPrivacy()
    {
        var settings = _services.Settings.Current;
        var summary = PrivacySummary.For(
            settings.TranscriptionProvider,
            toneMatching: settings.SmartCleanupPass && _services.Secrets.Has(SecretAccount.Gemini),
            _services.Identity.DisplayName);
        LeavesHeading.Text = "What leaves your PC";
        LeavesAudio.Text = summary.Audio;
        LeavesTranscript.Text = summary.Transcript;
        LeavesTerms.Text = summary.DictionaryTerms;
        LeavesOther.Text = "Never leaves this PC.";
        LeavesFooter.Text = summary.Footer;
    }

    /// <summary>
    /// Settings also change away from here: the tone pass turns itself off when
    /// its answers cannot be trusted, and a switch still showing it on would
    /// promise something that no longer happens.
    /// </summary>
    private void OnSettingsChanged(object? sender, SettingsChangedEventArgs e) => DispatcherQueue.TryEnqueue(() =>
    {
        _loading = true;
        TonePassToggle.IsOn = _services.Settings.Current.SmartCleanupPass;
        _loading = false;
        RefreshPrivacy();
    });

    private void OnSecretsChanged(object? sender, SecretChangedEventArgs e) => DispatcherQueue.TryEnqueue(() =>
    {
        TonePassToggle.IsEnabled = _services.Secrets.Has(SecretAccount.Gemini);
        RefreshPrivacy();
    });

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
        _openRouterEntries = entries;
        _fillingOpenRouterPicker = true;
        try
        {
            OpenRouterModelPicker.ItemsSource = entries.Select(m => m.Name).ToList();
            OpenRouterModelPicker.SelectedIndex = entries.FindIndex(m => m.Id == current);
        }
        finally
        {
            _fillingOpenRouterPicker = false;
        }
        OpenRouterModelPicker.IsEnabled = entries.Count > 0;
        OpenRouterModelPicker.PlaceholderText = entries.Count > 0 ? "Choose a model" : "Model list unavailable";
        OpenRouterModelNote.Text = entries.Count > 0
            ? $"{catalog.Count} speech-to-text models. Dictionary terms are left off for a model that can't take them."
            : "Couldn't load OpenRouter's model list — you can type a model in Advanced.";
    }

    private void OnOpenRouterModelChanged(object sender, SelectionChangedEventArgs e)
    {
        var index = OpenRouterModelPicker.SelectedIndex;
        if (_loading || _fillingOpenRouterPicker || index < 0 || index >= _openRouterEntries.Count)
        {
            return;
        }
        var chosen = _openRouterEntries[index].Id;
        _services.Settings.SetModelOverride(TranscriptionProvider.OpenRouter, chosen == OpenRouterApi.DefaultModel ? null : chosen);
        ServiceModel.Text = $"Model: {chosen}";
        if (SelectedService == TranscriptionProvider.OpenRouter)
        {
            ServiceModelBox.Text = _services.Settings.Current.ModelOverride(TranscriptionProvider.OpenRouter) ?? "";
        }
    }

    /// <summary>Whether Parakeet is on this PC, downloading, or neither, and what the buttons do about it.</summary>
    /// <param name="note">What just happened, shown instead of the resting status.</param>
    private void ShowParakeetState(string? note = null)
    {
        var model = ParakeetModel.V3;
        var installed = _services.IsParakeetInstalled;
        var downloading = _download is not null;
        ParakeetProgress.Visibility = downloading ? Visibility.Visible : Visibility.Collapsed;
        ParakeetDownloadButton.Visibility = installed ? Visibility.Collapsed : Visibility.Visible;
        ParakeetDownloadButton.Content = downloading ? "Cancel download" : "Download (740 MB)";
        ParakeetRemoveButton.Visibility = installed ? Visibility.Visible : Visibility.Collapsed;
        if (note is not null)
        {
            ParakeetStatus.Text = note;
        }
        else if (!downloading)
        {
            ParakeetStatus.Text = installed
                ? $"Ready. {model.Summary.Split(" · ")[0]}, detected as you speak, on this PC."
                : $"{model.DisplayName} isn't on this PC yet. Dictations made before it is are kept in History and transcribed once it arrives.";
        }
    }

    private async void OnParakeetDownload(object sender, RoutedEventArgs e)
    {
        if (_download is { } running)
        {
            running.Cancel();
            return;
        }
        _download = CancellationTokenSource.CreateLinkedTokenSource(_closing.Token);
        ParakeetProgress.Value = 0;
        ShowParakeetState("Downloading from huggingface.co…");
        // Created here, on the UI thread, so each report lands back on it.
        var progress = new Progress<double>(fraction =>
        {
            ParakeetProgress.Value = fraction;
            ParakeetStatus.Text = fraction < 1
                ? $"Downloading from huggingface.co… {fraction:P0}"
                : "Checking the download…";
        });
        string? note = null;
        try
        {
            await _services.DownloadParakeetAsync(progress, _download.Token);
        }
        catch (OperationCanceledException)
        {
            note = "Download paused. What arrived is kept; download again to carry on.";
        }
        catch (GgufInstallException ex)
        {
            note = ex.Message;
        }
        finally
        {
            _download.Dispose();
            _download = null;
        }
        if (!_closing.IsCancellationRequested)
        {
            ShowParakeetState(note);
        }
    }

    private async void OnParakeetRemove(object sender, RoutedEventArgs e)
    {
        ParakeetRemoveButton.IsEnabled = false;
        try
        {
            await _services.RemoveParakeetAsync(_closing.Token);
            ShowParakeetState();
        }
        catch (OperationCanceledException)
        {
            // The window closed while the model was being let go.
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            ShowParakeetState($"The model could not be removed: {ex.Message}");
        }
        finally
        {
            ParakeetRemoveButton.IsEnabled = true;
        }
    }

    private void OnAzureResourceChanged(object sender, RoutedEventArgs e)
    {
        var resource = AzureResourceBox.Text.Trim();
        if (resource != _services.Settings.Current.MicrosoftResource)
        {
            Update(s => s with { MicrosoftResource = resource });
        }
    }

    private async void OnSaveKey(object sender, RoutedEventArgs e)
    {
        var key = KeyBox.Password.Trim();
        var service = SelectedService;
        if (key.Length == 0 || service.SecretAccount() is not { } account)
        {
            KeyStatus.Text = "Paste a key first.";
            return;
        }
        _keyCheck?.Cancel();
        _keyCheck?.Dispose();
        _keyCheck = new CancellationTokenSource();
        SaveKeyButton.IsEnabled = false;
        KeyStatus.Text = $"Checking with {service.DisplayName()}…";
        try
        {
            switch (await _services.CheckKeyAsync(service, key, _keyCheck.Token))
            {
                case KeyCheck.Rejected rejected:
                    // A key the service refused is never stored.
                    KeyStatus.Text = $"{service.DisplayName()} rejected this key{(rejected.Message is { } m ? $": {m}" : ".")}";
                    return;
                case KeyCheck.Unreachable:
                    _services.Secrets.Save(account, key);
                    KeyStatus.Text = $"Saved. {service.DisplayName()} couldn't be reached to check it; it will be used next time you dictate.";
                    break;
                default:
                    _services.Secrets.Save(account, key);
                    KeyStatus.Text = "Saved and working.";
                    break;
            }
            KeyBox.Password = "";
            RemoveKeyButton.IsEnabled = true;
            TonePassToggle.IsEnabled = _services.Secrets.Has(SecretAccount.Gemini);
            // A key change unblocks rows waiting on an auth wall.
            _services.RetryQueue.RequestDrain(DrainTrigger.ApiKeyChanged);
        }
        catch (OperationCanceledException)
        {
            // The window closed mid-check.
        }
        catch (Exception ex) when (ex is System.ComponentModel.Win32Exception or ArgumentException or NotSupportedException)
        {
            KeyStatus.Text = $"The key could not be saved: {ex.Message}";
        }
        finally
        {
            SaveKeyButton.IsEnabled = true;
        }
    }

    private void OnRemoveKey(object sender, RoutedEventArgs e)
    {
        if (SelectedService.SecretAccount() is { } account)
        {
            _services.Secrets.Delete(account);
        }
        RefreshService();
    }

    private void OnSmartToggled(object sender, RoutedEventArgs e) => Update(s => s with { SmartTranscription = SmartToggle.IsOn });

    private void OnTonePassToggled(object sender, RoutedEventArgs e)
    {
        if (!_loading)
        {
            _services.Settings.SetSmartCleanupPass(TonePassToggle.IsOn);
        }
    }

    // Privacy

    private void OnRetentionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (RetentionPicker.SelectedIndex >= 0)
        {
            var days = Retentions[RetentionPicker.SelectedIndex].Days;
            Update(s => s with { AudioRetentionDays = days });
        }
    }

    private async void OnRemoveAllKeys(object sender, RoutedEventArgs e)
    {
        if (await ConfirmAsync(
                "Remove every saved API key?",
                "They are removed from Windows Credential Manager. Cloud services stop working until you add a key again.",
                "Remove all keys"))
        {
            _services.RemoveAllKeys();
            PrivacyStatus.Text = "All API keys removed.";
            RefreshService();
        }
    }

    private async void OnDeleteAllHistory(object sender, RoutedEventArgs e)
    {
        if (await ConfirmAsync(
                "Delete all dictation history?",
                "Audio, transcripts and what auto-learn remembers (including words you undid) are removed from this PC. Your Dictionary stays. This can't be undone.",
                "Delete everything"))
        {
            var stayed = _services.DeleteAllHistory();
            PrivacyStatus.Text = stayed == 0
                ? "History deleted."
                : $"History deleted, except {stayed} recording(s) another program has open. Try again in a moment.";
        }
    }

    private async Task<bool> ConfirmAsync(string title, string message, string action)
    {
        var dialog = new ContentDialog
        {
            Title = title,
            Content = message,
            PrimaryButtonText = action,
            CloseButtonText = "Cancel",
            DefaultButton = ContentDialogButton.Close,
            XamlRoot = Content.XamlRoot,
        };
        return await dialog.ShowAsync() == ContentDialogResult.Primary;
    }

    private void OnOpenDataFolder(object sender, RoutedEventArgs e) => Open(_services.Layout.Root);

    // Advanced

    private void OnLegacyToggled(object sender, RoutedEventArgs e) => Update(s => s with { UseLegacyTranscribeEndpoint = LegacyToggle.IsOn });

    /// <summary>
    /// The endpoint and model fields are applied together, and only when every
    /// one is valid: the endpoint receives the API key, and a model name is
    /// spliced into the request path.
    /// </summary>
    private void OnApplyAdvanced(object sender, RoutedEventArgs e)
    {
        var endpoint = EndpointBox.Text.Trim();
        var transcribe = TranscribeModelBox.Text.Trim();
        var cleanup = CleanupModelBox.Text.Trim();
        var serviceModel = ServiceModelBox.Text.Trim();
        var problem =
            (endpoint.Length > 0 ? GeminiConfig.EndpointOverrideProblem(endpoint) : null)
            ?? (transcribe.Length > 0 ? GeminiConfig.ModelOverrideProblem(transcribe) : null)
            ?? (cleanup.Length > 0 ? GeminiConfig.ModelOverrideProblem(cleanup) : null)
            ?? (serviceModel.Length > 0 ? SelectedService.ModelOverrideProblem(serviceModel) : null);
        if (problem is not null)
        {
            AdvancedStatus.Text = problem;
            return;
        }
        Update(s => s with
        {
            EndpointOverride = endpoint.Length > 0 ? endpoint : null,
            TranscribeModelOverride = transcribe.Length > 0 ? transcribe : null,
            CleanupModelOverride = cleanup.Length > 0 ? cleanup : null,
        });
        if (SelectedService != TranscriptionProvider.Gemini)
        {
            _services.Settings.SetModelOverride(SelectedService, serviceModel);
            if (SelectedService == TranscriptionProvider.OpenRouter)
            {
                RefreshService(); // the Transcription page's picker shows the same model
            }
        }
        AdvancedStatus.Text = "Applied. The next dictation uses these.";
    }

    private void OnOpenLog(object sender, RoutedEventArgs e) => Open(File.Exists(_logFile) ? _logFile : Path.GetDirectoryName(_logFile)!);

    private void Update(Func<SettingsSnapshot, SettingsSnapshot> change)
    {
        if (!_loading)
        {
            _services.Settings.Update(change);
        }
    }

    private static void Open(string path) =>
        Process.Start(new ProcessStartInfo { FileName = path, UseShellExecute = true })?.Dispose();
}
