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
using WhisperJot.Core.Secrets;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription;
using WhisperJot.Platform.Windows;

namespace WhisperJot.App;

/// <summary>The essentials: service and key, transcription style, dictation key, retention.</summary>
[System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1001:Types that own disposable fields should be disposable",
    Justification = "A Window is released by closing it; Closed cancels and disposes the key check.")]
public sealed partial class SettingsWindow : Window
{
    /// <summary>The services available on Windows today, in the order shown.</summary>
    private static readonly TranscriptionProvider[] Services = [TranscriptionProvider.Gemini, TranscriptionProvider.OpenAI];

    private static readonly HotkeyKey[] Hotkeys = [HotkeyKey.RightControl, HotkeyKey.RightAlt];

    /// <summary>Retention choices: days, with 0 keeping forever and -1 never keeping audio.</summary>
    private static readonly (string Label, int Days)[] Retentions =
    [
        ("For 1 day", 1),
        ("For 7 days", 7),
        ("For 30 days", 30),
        ("Forever", 0),
        ("Never (turns off Retry)", -1),
    ];

    private readonly WhisperJotServices _services;
    private readonly LaunchAtSignIn _launchAtSignIn;
    private readonly string _logFile;
    private CancellationTokenSource? _keyCheck;
    private bool _loading;

    public SettingsWindow(WhisperJotServices services, string logFile)
    {
        InitializeComponent();
        _services = services;
        _launchAtSignIn = new LaunchAtSignIn(services.Identity);
        _logFile = logFile;
        var scale = OverlayWindow.ScaleFor(WinRT.Interop.WindowNative.GetWindowHandle(this));
        AppWindow.Resize(new SizeInt32(
            (int)((double)Application.Current.Resources["JotSettingsWidth"] * scale),
            (int)((double)Application.Current.Resources["JotSettingsHeight"] * scale)));
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico"));
        Title = $"{services.Identity.DisplayName} Settings";
        Closed += (_, _) =>
        {
            _keyCheck?.Cancel();
            _keyCheck?.Dispose();
        };
        Load();
    }

    private TranscriptionProvider SelectedService =>
        ServicePicker.SelectedIndex >= 0 ? Services[ServicePicker.SelectedIndex] : TranscriptionProvider.Gemini;

    private void Load()
    {
        _loading = true;
        var settings = _services.Settings.Current;
        foreach (var service in Services)
        {
            ServicePicker.Items.Add(service.DisplayName());
        }
        ServicePicker.SelectedIndex = Math.Max(0, Array.IndexOf(Services, settings.TranscriptionProvider));
        foreach (var key in Hotkeys)
        {
            HotkeyPicker.Items.Add(key.DisplayName());
        }
        HotkeyPicker.SelectedIndex = Math.Max(0, Array.IndexOf(Hotkeys, settings.HotkeyKey));
        foreach (var (label, _) in Retentions)
        {
            RetentionPicker.Items.Add(label);
        }
        RetentionPicker.SelectedIndex = Math.Max(0, Array.FindIndex(Retentions, r => r.Days == settings.AudioRetentionDays));
        SmartToggle.IsOn = settings.SmartTranscription;
        TonePassToggle.IsOn = settings.SmartCleanupPass;
        SoundsToggle.IsOn = settings.SoundsEnabled;
        _loading = false;
        RefreshKeyState();
        LoadStartupState();
    }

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
                KeyStatus.Text = "Windows has this app's startup turned off; turn it on in Settings › Apps › Startup.";
            }
        }
        catch (Exception ex) when (IsStartupFailure(ex))
        {
            KeyStatus.Text = $"Couldn't change startup: {ex.Message}";
        }
    }

    /// <summary>What StartupTask (packaged) or the Run key (unpackaged) can throw.</summary>
    private static bool IsStartupFailure(Exception e) =>
        e is UnauthorizedAccessException or System.Security.SecurityException or IOException
            or ArgumentException or System.Runtime.InteropServices.COMException;

    private void OnSoundsToggled(object sender, RoutedEventArgs e)
    {
        if (!_loading)
        {
            var on = SoundsToggle.IsOn;
            _services.Settings.Update(s => s with { SoundsEnabled = on });
        }
    }

    private void RefreshKeyState()
    {
        var service = SelectedService;
        var hasKey = service.SecretAccount() is { } account && _services.Secrets.Has(account);
        KeyBox.Password = "";
        KeyBox.PlaceholderText = hasKey ? "A key is saved; paste a new one to replace it" : $"Paste your {service.DisplayName()} API key";
        RemoveKeyButton.IsEnabled = hasKey;
        KeyStatus.Text = hasKey ? $"Your {service.DisplayName()} key is saved in Windows Credential Manager." : "";
        // Smart transcription is a Gemini feature; the tone pass needs a Gemini key.
        SmartToggle.IsEnabled = service == TranscriptionProvider.Gemini;
        TonePassToggle.IsEnabled = _services.Secrets.Has(SecretAccount.Gemini);
    }

    private void OnServiceChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_loading)
        {
            return;
        }
        var service = SelectedService;
        _services.Settings.Update(s => s with { TranscriptionProvider = service });
        RefreshKeyState();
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
        catch (Exception ex) when (ex is System.ComponentModel.Win32Exception or ArgumentException)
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
        RefreshKeyState();
    }

    private void OnSmartToggled(object sender, RoutedEventArgs e)
    {
        if (!_loading)
        {
            var on = SmartToggle.IsOn;
            _services.Settings.Update(s => s with { SmartTranscription = on });
        }
    }

    private void OnTonePassToggled(object sender, RoutedEventArgs e)
    {
        if (!_loading)
        {
            _services.Settings.SetSmartCleanupPass(TonePassToggle.IsOn);
        }
    }

    private void OnHotkeyChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_loading && HotkeyPicker.SelectedIndex >= 0)
        {
            var key = Hotkeys[HotkeyPicker.SelectedIndex];
            _services.Settings.Update(s => s with { HotkeyKey = key });
        }
    }

    private void OnRetentionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_loading && RetentionPicker.SelectedIndex >= 0)
        {
            var days = Retentions[RetentionPicker.SelectedIndex].Days;
            _services.Settings.Update(s => s with { AudioRetentionDays = days });
        }
    }

    private void OnOpenDataFolder(object sender, RoutedEventArgs e) => Open(_services.Layout.Root);

    private void OnOpenLog(object sender, RoutedEventArgs e) => Open(File.Exists(_logFile) ? _logFile : Path.GetDirectoryName(_logFile)!);

    private static void Open(string path) =>
        Process.Start(new ProcessStartInfo { FileName = path, UseShellExecute = true })?.Dispose();
}
