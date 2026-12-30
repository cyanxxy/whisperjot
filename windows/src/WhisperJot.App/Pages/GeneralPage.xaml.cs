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
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Settings;
using WhisperJot.Platform.Windows;

namespace WhisperJot.App.Pages;

/// <summary>The dictation key and how the app starts.</summary>
public sealed partial class GeneralPage : UserControl, IWindowPage
{
    private static readonly HotkeyKey[] Hotkeys = [.. HotkeyKeyPolicy.All];

    private readonly SettingsStore _settings;
    private readonly LaunchAtSignIn _launchAtSignIn;
    private HotkeyKey? _shownKey;
    private bool _loading;
    /// <summary>A change to starting at sign-in is being made: reading it now could show the old answer.</summary>
    private bool _changingStartup;

    public GeneralPage(WhisperJotServices services)
    {
        InitializeComponent();
        _settings = services.Settings;
        _launchAtSignIn = new LaunchAtSignIn(services.Identity);
        Header.Subtitle = $"Your dictation key and how {services.Identity.DisplayName} starts.";
        _loading = true;
        foreach (var key in Hotkeys)
        {
            HotkeyPicker.Items.Add(key.DisplayName());
        }
        _loading = false;
        Show(_settings.Current);
        _settings.Changed += OnSettingsChanged;
    }

    void IWindowPage.OnShown() => LoadStartupState();

    void IWindowPage.OnClosed() => _settings.Changed -= OnSettingsChanged;

    private void OnSettingsChanged(object? sender, SettingsChangedEventArgs e) =>
        DispatcherQueue.TryEnqueue(() => Show(_settings.Current));

    private void Show(SettingsSnapshot settings)
    {
        _loading = true;
        HotkeyPicker.SelectedIndex = Math.Max(0, Array.IndexOf(Hotkeys, settings.HotkeyKey));
        DoubleTapToggle.IsOn = settings.DoubleTapLock;
        _loading = false;
        ShowKey(settings.HotkeyKey);
    }

    /// <summary>The key drawn as keycaps, with how to use it.</summary>
    private void ShowKey(HotkeyKey key)
    {
        if (key == _shownKey)
        {
            return;
        }
        var first = _shownKey is null;
        _shownKey = key;
        HotkeyHelp.Text = key.HowToUse();
        KeyCaps.Children.Clear();
        foreach (var cap in key.DisplayName().Split(" + "))
        {
            KeyCaps.Children.Add(new Border
            {
                Style = (Style)Application.Current.Resources["JotKeyCapStyle"],
                Child = new TextBlock { Text = cap, Style = (Style)Application.Current.Resources["BodyStrongTextBlockStyle"] },
            });
        }
        if (!first)
        {
            Motion.Pop(KeyCaps);
        }
    }

    private void OnHotkeyChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_loading && HotkeyPicker.SelectedIndex >= 0)
        {
            var key = Hotkeys[HotkeyPicker.SelectedIndex];
            _settings.Update(s => s with { HotkeyKey = key });
        }
    }

    private void OnDoubleTapToggled(object sender, RoutedEventArgs e)
    {
        if (!_loading)
        {
            // Read now: an edit made while settings.json is unreadable is replayed later.
            var on = DoubleTapToggle.IsOn;
            _settings.Update(s => s with { DoubleTapLock = on });
        }
    }

    private async void LoadStartupState()
    {
        if (_changingStartup)
        {
            return;
        }
        try
        {
            var enabled = await _launchAtSignIn.IsEnabledAsync();
            if (!_changingStartup)
            {
                ShowStartup(enabled);
            }
        }
        catch (Exception e) when (IsStartupFailure(e))
        {
            StartupToggle.IsEnabled = false;
            StartupCard.Description = "Windows couldn't say whether this is on.";
        }
    }

    private void ShowStartup(bool enabled)
    {
        _loading = true;
        StartupToggle.IsEnabled = true;
        StartupToggle.IsOn = enabled;
        StartupCard.Description = "";
        _loading = false;
    }

    private async void OnStartupToggled(object sender, RoutedEventArgs e)
    {
        if (_loading)
        {
            return;
        }
        var wanted = StartupToggle.IsOn;
        _changingStartup = true;
        StartupToggle.IsEnabled = false;
        StartupBar.IsOpen = false;
        try
        {
            var actual = await _launchAtSignIn.SetAsync(wanted);
            ShowStartup(actual);
            if (actual != wanted)
            {
                // Turned off in Windows (Task Manager or Settings › Apps › Startup): only there can it be turned back on.
                Warn("Windows has this app's startup turned off; turn it on in Settings › Apps › Startup.");
            }
        }
        catch (Exception ex) when (IsStartupFailure(ex))
        {
            ShowStartup(!wanted);
            Warn($"Couldn't change startup: {ex.Message}");
        }
        finally
        {
            _changingStartup = false;
        }
    }

    private void Warn(string message) => Dialogs.Say(StartupBar, message, InfoBarSeverity.Warning);

    /// <summary>What StartupTask (packaged) or the Run key (unpackaged) can throw.</summary>
    private static bool IsStartupFailure(Exception e) =>
        e is UnauthorizedAccessException or System.Security.SecurityException or IOException
            or ArgumentException or System.Runtime.InteropServices.COMException;
}
