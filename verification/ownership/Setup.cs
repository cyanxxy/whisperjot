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
using WhisperJot.Core.Identity;
using WhisperJot.Core.Secrets;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription;

// The actual handlers use these in-memory adapters. No WinUI, Credential
// Manager, registry, StartupTask or remote provider is accessed.
internal sealed class Setup
{
    private enum InfoBarSeverity { Informational, Warning, Error, Success }
    private sealed class Field
    {
        internal string Password = "candidate";
        internal string Text = "fixture";
    }

    private sealed class Services
    {
        internal SettingsSnapshot Current = new() { MicrosoftResource = "fixture" };
        internal readonly TaskCompletionSource<KeyCheck> Answer = new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal readonly InMemorySecretStore Secrets = new();
        internal long Generation;
        internal long KeyRemovalGeneration;
        internal bool Drained;
        internal Services Settings => this;
        internal Services RetryQueue => this;
        internal void RequestDrain(DrainTrigger trigger) => Drained = trigger == DrainTrigger.ApiKeyChanged;
        internal void Update(Func<SettingsSnapshot, SettingsSnapshot> change) => Current = change(Current);
        internal TranscriptionSelection CaptureSelection() =>
            TranscriptionSelection.Capture(Current, currentSettings: () => Current, credentialVersion: _ => Generation);
        internal Task<KeyCheck> CheckKeyAsync(TranscriptionProvider provider, string key, CancellationToken token)
        {
            Require(provider == Current.TranscriptionProvider && key == "candidate", "wrong key dispatch");
            return Answer.Task;
        }
    }

    private readonly Services _services = new();
    private readonly Field KeyBox = new(), AzureResourceBox = new();
    private readonly CancellationTokenSource _closing = new();
    private readonly Dictionary<TranscriptionProvider, CancellationTokenSource> _keyChecks = [];
    private TranscriptionProvider? _shown;
    private TranscriptionProvider Service => _services.Current.TranscriptionProvider;
    private string _message = "";
    private InfoBarSeverity _severity;
    private void Refresh() { }
    private void RefreshIfOpen() { }
    private void Note(TranscriptionProvider provider, string message, InfoBarSeverity severity) =>
        (_message, _severity) = (message, severity);

    /* save handlers */

    private static void Require(bool ok, string detail)
    {
        if (!ok) { throw new InvalidOperationException(detail); }
    }

    internal static async Task CheckAsync()
    {
        var stalePage = new Setup { _shown = TranscriptionProvider.OpenAI };
        Require(stalePage.SaveKey().IsCompletedSuccessfully && stalePage._keyChecks.Count == 0,
            "dispatched a key from the previous provider's field");
        stalePage._closing.Dispose();
        int count = 0;
        foreach (var provider in Enum.GetValues<TranscriptionProvider>().Where(p => p.SecretAccount() is not null))
        foreach (var reply in new KeyCheck[] { new KeyCheck.Valid(), new KeyCheck.Unreachable(), new KeyCheck.Rejected("private echo") })
        foreach (var edit in new[] { "none", "provider", "key", "credential", "removeAll", "close", "endpoint", "resource", "draft" })
        {
            if (edit == "endpoint" && provider != TranscriptionProvider.Gemini) { continue; }
            if ((edit is "resource" or "draft") && provider != TranscriptionProvider.Microsoft) { continue; }
            var page = new Setup { _shown = provider };
            var services = page._services;
            services.Update(s => s with { TranscriptionProvider = provider });
            var pending = page.SaveKey();
            Require(!pending.IsCompleted, "no check to suspend");
            switch (edit)
            {
                case "provider": services.Update(s => s with { TranscriptionProvider = TranscriptionProvider.Gguf }); break;
                case "key": page.KeyBox.Password = "replacement"; break;
                case "credential": services.Generation++; break;
                case "removeAll": services.KeyRemovalGeneration++; break;
                case "close": page._closing.Cancel(); break;
                case "endpoint": services.Update(s => s with { EndpointOverride = "https://new.invalid" }); break;
                case "resource": services.Update(s => s with { MicrosoftResource = "other" }); break;
                case "draft": page.AzureResourceBox.Text = "draft"; break;
            }
            services.Answer.SetResult(reply);
            await pending;
            bool save = edit == "none" && reply is not KeyCheck.Rejected;
            string description = $"{provider} {edit} {reply.GetType().Name}";
            Require(services.Secrets.Read(provider.SecretAccount()!.Value) == (save ? "candidate" : null), description);
            Require(services.Drained == save && page._keyChecks.Count == 0, "drain or spinner " + description);
            Require(!page._message.Contains("private echo", StringComparison.Ordinal), "server echo " + description);
            if (edit == "none")
            {
                Require(page._severity == (reply is KeyCheck.Valid ? InfoBarSeverity.Success
                    : reply is KeyCheck.Unreachable ? InfoBarSeverity.Warning : InfoBarSeverity.Error), description);
            }
            page._closing.Dispose();
            count++;
        }

        AppFolders.IsPackaged = false;
        var startup = new LaunchAtSignIn(WhisperJotServices.LoadIdentity());
        const string exe = @"C:\Program Files\Example.exe";
        const string command = "\"" + exe + "\"";
        FakeProcess.ProcessPath = exe;
        foreach (var stale in new object?[] { null, 2, exe, command + " --other", "\"C:\\old.exe\"" })
        {
            Registry.Value = stale;
            Require(!await startup.IsEnabledAsync(), "stale command");
            Require(await startup.SetAsync(true) && Equals(Registry.Value, command), "enable");
            Require(await startup.IsEnabledAsync(), "current command");
            Require(!await startup.SetAsync(false) && Registry.Value is null, "disable");
        }
        Registry.Value = command.ToUpperInvariant();
        Require(await startup.IsEnabledAsync(), "path casing");
        FakeProcess.ProcessPath = new string('x', 258);
        Require(await startup.SetAsync(true) && await startup.IsEnabledAsync(), "260-character command");
        foreach (var unavailable in new[] { null, "", new string('x', 259) })
        {
            FakeProcess.ProcessPath = unavailable;
            Require(!await startup.IsEnabledAsync(), "unknown or too long executable");
            try { await startup.SetAsync(true); throw new InvalidOperationException("invalid path accepted"); }
            catch (IOException) { Require(Registry.Value is string, "invalid path removed the value"); }
        }
        Console.WriteLine($"PASS {count} credential checks and unpackaged startup commands");
    }
}

internal static class FakeProcess { internal static string? ProcessPath; }
internal sealed class Registry : IDisposable
{
    internal static readonly Registry CurrentUser = new();
    internal static object? Value;
    internal Registry OpenSubKey(string path) => this;
    internal Registry CreateSubKey(string path) => this;
    internal object? GetValue(string name) => Value;
    internal void SetValue(string name, string command) => Value = command;
    internal void DeleteValue(string name, bool throwOnMissingValue) => Value = null;
    public void Dispose() { }
}

internal enum StartupTaskState { Enabled, EnabledByPolicy }
internal class StartupTask
{
    internal static Task<StartupTask> GetAsync(string id) => throw new InvalidOperationException("unexpected packaged call");
    internal StartupTaskState State => throw new InvalidOperationException();
    internal Task<StartupTaskState> RequestEnableAsync() => throw new InvalidOperationException();
    internal void Disable() => throw new InvalidOperationException();
}

/* sign in */
