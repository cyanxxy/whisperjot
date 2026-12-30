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
using WhisperJot.App.Controls;
using WhisperJot.Core.History;
using WhisperJot.Core.Presentation;
using WhisperJot.Core.Secrets;
using WhisperJot.Core.Settings;
using WhisperJot.Platform.Windows;

namespace WhisperJot.App.Pages;

/// <summary>What leaves the PC, how long recordings stay, and taking it all away.</summary>
public sealed partial class PrivacyPage : UserControl, IWindowPage
{
    /// <summary>Retention choices, as on macOS: days, with 0 keeping forever and -1 never keeping audio.</summary>
    private static readonly (string Label, int Days)[] StandardRetentions =
    [
        ("Never (turns off Retry)", RetentionPolicy.NeverKeep),
        ("24 hours", 1),
        ("7 days", 7),
        ("30 days", 30),
        ("Forever", RetentionPolicy.KeepForever),
    ];

    private readonly WhisperJotServices _services;
    private readonly List<int> _retentions = [];
    private bool _loading;

    public PrivacyPage(WhisperJotServices services)
    {
        InitializeComponent();
        _services = services;
        _loading = true;
        foreach (var (label, days) in StandardRetentions)
        {
            _retentions.Add(days);
            RetentionPicker.Items.Add(label);
        }
        _loading = false;
        Show();
        _services.Settings.Changed += OnSettingsChanged;
        _services.Secrets.Changed += OnSecretsChanged;
    }

    void IWindowPage.OnShown() => Show();

    void IWindowPage.OnClosed()
    {
        _services.Settings.Changed -= OnSettingsChanged;
        _services.Secrets.Changed -= OnSecretsChanged;
    }

    private void OnSettingsChanged(object? sender, SettingsChangedEventArgs e) => DispatcherQueue.TryEnqueue(Show);

    private void OnSecretsChanged(object? sender, SecretChangedEventArgs e) => DispatcherQueue.TryEnqueue(Show);

    /// <summary>What leaves the PC, which the service, the tone pass and the Gemini key decide together.</summary>
    private void Show()
    {
        var settings = _services.Settings.Current;
        ShowRetention(settings.AudioRetentionDays);
        var summary = PrivacySummary.For(
            settings.TranscriptionProvider,
            toneMatching: settings.SmartCleanupPass && _services.HasKeyOrUnknown(SecretAccount.Gemini),
            _services.Identity.DisplayName);
        LeavesAudio.Text = summary.Audio;
        LeavesTranscript.Text = summary.Transcript;
        LeavesTerms.Text = summary.DictionaryTerms;
        LeavesFooter.Text = summary.Footer;
    }

    /// <summary>A number of days not on the list (an edited settings file) is shown as itself: showing "Never" instead would be untrue.</summary>
    private void ShowRetention(int days)
    {
        _loading = true;
        if (!_retentions.Contains(days))
        {
            _retentions.Add(days);
            RetentionPicker.Items.Add($"{days} days");
        }
        RetentionPicker.SelectedIndex = _retentions.IndexOf(days);
        _loading = false;
    }

    private void OnRetentionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_loading && RetentionPicker.SelectedIndex >= 0)
        {
            var days = _retentions[RetentionPicker.SelectedIndex];
            _services.Settings.Update(s => s with { AudioRetentionDays = days });
        }
    }

    private void OnOpenDataFolder(object sender, RoutedEventArgs e)
    {
        if (!ShellOpen.TryOpen(_services.Layout.Root, out var problem))
        {
            Say($"The folder could not be opened: {problem}", InfoBarSeverity.Error);
        }
    }

    private async void OnRemoveAllKeys(object sender, RoutedEventArgs e)
    {
        if (!await Dialogs.ConfirmAsync(
                XamlRoot,
                "Remove every saved API key?",
                "They are removed from Windows Credential Manager. Cloud services stop working until you add a key again.",
                "Remove all keys"))
        {
            return;
        }
        try
        {
            _services.RemoveAllKeys();
            Say("All API keys removed.", InfoBarSeverity.Success);
        }
        catch (Win32Exception ex)
        {
            Say($"Not every key could be removed: {ex.Message}", InfoBarSeverity.Error);
        }
    }

    private async void OnDeleteAllHistory(object sender, RoutedEventArgs e)
    {
        if (!await Dialogs.ConfirmAsync(
                XamlRoot,
                "Delete all dictation history?",
                "Audio, transcripts and what was learned from your fixes, including the words you told it not to learn, are removed from this PC. Your Dictionary stays. This can't be undone.",
                "Delete History"))
        {
            return;
        }
        var (stayed, evidenceCleared) = _services.DeleteAllHistory();
        if (!evidenceCleared)
        {
            var recordings = stayed > 0 ? $" {stayed} recording(s) also remain." : "";
            Say($"Learning history could not be cleared from disk.{recordings} Try deleting History again.", InfoBarSeverity.Warning);
        }
        else if (stayed == 0)
        {
            Say("History deleted.", InfoBarSeverity.Success);
        }
        else
        {
            Say($"History deleted, except {stayed} recording(s) another program has open. Try again in a moment.", InfoBarSeverity.Warning);
        }
    }

    private void Say(string message, InfoBarSeverity severity) => Dialogs.Say(ResultBar, message, severity);
}
