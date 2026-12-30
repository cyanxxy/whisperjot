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
using WhisperJot.Core.History;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Secrets;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription;

namespace PreferenceChecks;

internal enum Visibility { Visible, Collapsed }
internal enum InfoBarSeverity { Warning, Error, Success }
internal sealed class SelectionChangedEventArgs {}
internal sealed class RoutedEventArgs {}

// WinUI ToggleSwitch.Toggled, reviewed 2026-12-26. Changing the value
// during Show also calls the handler. A user can only edit enabled controls.
internal sealed class Control
{
    internal Action? Changed;
    private bool _on;
    private int _index = -1;
    internal bool IsOn
    {
        get => _on;
        set { if (_on != value) { _on = value; Changed?.Invoke(); } }
    }
    internal int SelectedIndex
    {
        get => _index;
        set { if (_index != value) { _index = value; Changed?.Invoke(); } }
    }
    internal bool IsEnabled = true, IsOpen;
    internal string Text = "", Description = "", Subtitle = "", PlaceholderText = "", Header = "";
    internal Visibility Visibility;
    internal InfoBarSeverity Severity;
    internal List<string> Items = [];
}

internal static class Dialogs
{
    internal static void Say(Control bar, string message, InfoBarSeverity severity)
    {
        bar.IsOpen = true;
        bar.Severity = severity;
        bar.Description = message;
    }
}

internal class Dispatcher
{
    internal Dispatcher DispatcherQueue => this;
    private readonly Queue<Action> _work = [];
    internal void TryEnqueue(Action callback) => _work.Enqueue(callback);
    internal void Drain()
    {
        for (int i = 0; _work.TryDequeue(out var callback); i++)
        {
            if (i > 100) { throw new InvalidOperationException("self-sustaining control update"); }
            callback();
        }
    }
}

internal sealed class LaunchAtSignIn
{
    internal bool Actual;
    internal bool Accept = true;
    internal bool RefuseRead;
    internal bool RefuseWrite;
    internal Task<bool> IsEnabledAsync() => RefuseRead
        ? Task.FromException<bool>(new IOException("read"))
        : Task.FromResult(Actual);
    internal Task<bool> SetAsync(bool enabled)
    {
        if (RefuseWrite) { return Task.FromException<bool>(new IOException("write")); }
        if (Accept) { Actual = enabled; }
        return Task.FromResult(Actual);
    }
}

internal sealed class WhisperJotServices(SettingsStore settings)
{
    internal static bool HasLocalEngine => true;
    internal bool HasSpeechDetector, HasGemini;
    internal bool RefuseCredentialRead;
    internal bool Has(SecretAccount account) => RefuseCredentialRead
        ? throw new Win32Exception(1312) : account == SecretAccount.Gemini && HasGemini;
    /* key presence */
    internal WhisperJotServices Identity => this;
    internal string DisplayName => "Test";
    internal SettingsStore Settings => settings;
    internal LaunchAtSignIn Startup { get; } = new();
    internal WhisperJotServices Secrets => this;
    internal event EventHandler<SecretChangedEventArgs>? Changed;
    internal event EventHandler? LocalModelChanged;
    internal void RefreshCapabilities()
    {
        Changed?.Invoke(this, new SecretChangedEventArgs(SecretAccount.Gemini));
        LocalModelChanged?.Invoke(this, EventArgs.Empty);
    }
}

internal sealed class GeneralPage : Dispatcher
{
    internal void ReadStartup() => LoadStartupState();
    /* GeneralPage */

internal sealed class DictationPage : Dispatcher
{
    internal Control[] Switches => [SoundsToggle, RestingToggle, LearnToggle, NoiseToggle, GateToggle, SmartToggle, ToneToggle];
    /* DictationPage */

internal sealed class AdvancedPage : Dispatcher
{
    internal void Apply() => OnApply(this, new());
    /* AdvancedPage */

internal sealed class RetentionPickerPage
{
    private readonly WhisperJotServices _services;
    private readonly List<int> _retentions = [];
    private bool _loading;
    internal readonly Control RetentionPicker = new();
    /* retention */
    internal void Choose(int days)
    {
        int index = _retentions.IndexOf(days);
        Assert.True(index >= 0);
        RetentionPicker.SelectedIndex = index;
    }
}

internal sealed class Runtime
{
    private sealed class Owner : SynchronizationContext
    {
        internal readonly Queue<Action> Pending = [];
        public override void Post(SendOrPostCallback d, object? state) => Pending.Enqueue(() => d(state));
    }

    private readonly Owner _owner = new();
    private readonly CancellationToken _lifetime = CancellationToken.None;
    private int _disposed;
    private SettingsSnapshot _lastSettings;
    private SettingsStore Settings { get; }
    private readonly RetentionPolicy _retention;
    private readonly HotkeyKeyboard _keyboard;
    private Runtime Hook => this;
    private readonly Queue<Action> _posts = [];
    internal Queue<Action> Sweeps { get; } = [];
    internal TimeSpan Now;
    internal HotkeyRouter Router => _keyboard.Router;
    internal int Days => _lastSettings.AudioRetentionDays;
    private readonly HashSet<PhysicalKey> _held = [];
    internal List<HotkeyEffects> Emissions = [];
    internal Runtime(SettingsStore store, RetentionPolicy retention)
    {
        Settings = store;
        var initial = store.Current;
        _lastSettings = initial;
        _retention = retention;
        _keyboard = new HotkeyKeyboard(initial.HotkeyKey, _held.Contains);
        _keyboard.Router.DoubleTapLockEnabled = initial.DoubleTapLock;
    }

    private static class Log
    {
        internal static void AudioPurged(object logger, int count) {}
        internal static void PurgeFailed(object logger, Exception error) => throw new InvalidOperationException("purge", error);
    }

    private readonly object _log = new();
    internal HotkeyEffects Edge(bool down)
    {
        var binding = _keyboard.Key;
        var owner = !binding.IsCombo() ? HotkeyKeyboard.SingleKey(binding)
            : binding == HotkeyKey.AltSpace ? PhysicalKey.LeftAlt : PhysicalKey.LeftControl;
        var trigger = binding == HotkeyKey.ControlWin ? PhysicalKey.LeftWin : PhysicalKey.Space;
        if (down)
        {
            Assert.True(_held.Add(owner));
            var first = _keyboard.KeyDown(owner, (int)owner, Now);
            if (!binding.IsCombo()) { return first.Effects; }
            Assert.Null(first.Effects.Intent);
            Assert.True(_held.Add(trigger));
            return _keyboard.KeyDown(trigger, (int)trigger, Now).Effects;
        }
        if (binding.IsCombo())
        {
            Assert.True(_held.Remove(trigger));
            Assert.True(_keyboard.KeyUp(trigger, (int)trigger, Now).Consume);
        }
        Assert.True(_held.Remove(owner));
        return _keyboard.KeyUp(owner, (int)owner, Now).Effects;
    }

    private void Post(Action callback) => _posts.Enqueue(callback);
    private void Emit(HotkeyEffects effects) => Emissions.Add(effects);
    internal void Queue(SettingsChangedEventArgs snapshot) => OnSettingsChanged(null, snapshot);
    internal void Stop() => _disposed = 1;
    internal void Apply(SettingsChangedEventArgs snapshot)
    {
        Queue(snapshot);
        Flush();
    }

    internal void Flush()
    {
        while (_owner.Pending.TryDequeue(out var callback)) { callback(); }
        while (_posts.TryDequeue(out var post)) { post(); }
    }
    internal void Drain()
    {
        while (Sweeps.TryDequeue(out var sweep)) { sweep(); }
    }
    /* subscriber */
}
