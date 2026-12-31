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

using System.Globalization;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.History;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Identity;
using WhisperJot.Core.Secrets;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Tests.Session;
using WhisperJot.Core.Transcription;
using WhisperJot.Core.Transcription.Gguf;
using WhisperJot.Platform.Windows;

// All invocations belong to one xUnit class and run serially.
internal sealed class Scenario : IDisposable
{
    internal static Scenario Current { get; private set; } = null!;
    internal readonly StringWriter Output = new(CultureInfo.InvariantCulture);
    internal readonly StringWriter Errors = new(CultureInfo.InvariantCulture);
    internal readonly HashSet<SecretAccount> Available = [];
    internal readonly List<TranscriptionProvider> Requests = [];
    internal readonly List<string> Downloads = [];
    internal readonly FileLayout Layout = new(Directory.CreateTempSubdirectory("cli-session-").FullName);
    internal readonly FakeTimeProvider Clock = new();
    internal readonly FakeInserter Inserter = new();
    internal readonly FakeCapture Capture;
    internal string Timeline = "HUSQ";
    internal bool Installed;
    internal bool Runtime;
    internal bool RefuseDownload;
    internal string? Folder;
    internal bool Started, Created, Disposed;
    internal bool QueueStopping, DrainStarted, Prewarmed, RefuseCredentials;
    internal bool InterruptDrain;
    internal bool InlineInterrupt;
    internal bool LateTimeout;
    internal bool? Ready;
    internal bool? Accepted;
    internal TranscriptionProvider Chosen;
    internal string? Model;
    internal SecretAccount? Saved;
    internal string Typed = "";
    internal int Index;

    internal Scenario()
    {
        Current = this;
        Capture = new FakeCapture(Clock);
        ProbeConsole.Reset();
    }

    internal int Run(params string[] args)
    {
        var before = SynchronizationContext.Current;
        var result = Program.Invoke(args);
        Assert.Same(before, SynchronizationContext.Current);
        Assert.Equal(Created, Disposed);
        if (Created)
        {
            using var next = DataFolderLock.TryAcquire(Layout);
            Assert.NotNull(next);
        }
        return result;
    }

    public void Dispose()
    {
        ProbeConsole.Reset();
        Output.Dispose();
        Errors.Dispose();
        Directory.Delete(Layout.Root, recursive: true);
    }
}

// Console.CancelKeyPress and Console.ReadKey semantics, .NET 10 reference,
// checked 2026-12-26. No OS signal, keyboard read or console output.
internal static class ProbeConsole
{
    internal sealed class Signal : EventArgs { public bool Cancel { get; set; } }
    internal static event EventHandler<Signal>? CancelKeyPress;
    internal static void Reset() => CancelKeyPress = null;
    internal static void Interrupt()
    {
        var e = new Signal();
        CancelKeyPress?.Invoke(null, e);
        Assert.True(e.Cancel);
    }

    internal static TextWriter Error => Scenario.Current.Errors;
    internal static void Write(string text) => Scenario.Current.Output.Write(text);
    internal static void WriteLine(string text = "") => Scenario.Current.Output.WriteLine(text);
    internal static ConsoleKeyInfo ReadKey(bool intercept)
    {
        Assert.True(intercept);
        var run = Scenario.Current;
        var c = run.Typed[run.Index++];
        var key = c switch { '\r' => ConsoleKey.Enter, '\b' => ConsoleKey.Backspace, _ => ConsoleKey.A };
        return new ConsoleKeyInfo(c, key, false, false, false);
    }
}

namespace WhisperJot.Platform.Windows
{
    internal static class CrashLog
    {
        public static void Install(ILogger log, Action flush) => log.LogDebug("probe");
    }

    internal sealed class CredentialManagerSecretStore(string service)
    {
        public void Save(SecretAccount account, string value)
        {
            Assert.NotEmpty(service);
            Assert.Equal("fixture", value);
            if (Scenario.Current.RefuseCredentials) { throw new System.ComponentModel.Win32Exception("private detail"); }
            Scenario.Current.Saved = account;
        }
    }

    internal sealed class Presence
    {
        public bool Has(SecretAccount account) => Scenario.Current.RefuseCredentials
            ? throw new System.ComponentModel.Win32Exception("private detail")
            : Scenario.Current.Available.Contains(account);
    }

    internal static class GgufRuntime
    {
        internal static bool IsPresent => Scenario.Current.Runtime;
    }

    internal sealed partial class WhisperJotServices : IAsyncDisposable
    {
        private readonly Scenario _run = Scenario.Current;
        private readonly DataFolderLock _held;
        private readonly SynchronizationContext _owner;
        public AppIdentity Identity { get; } = LoadIdentity();
        public FileLayout Layout => _run.Layout;
        public SettingsStore Settings { get; }
        public DictationCoordinator Coordinator { get; }
        public Presence Secrets { get; } = new();
        public static bool HasLocalEngine => GgufRuntime.IsPresent;
        public static readonly GgufModel Import = LocalModels.BuiltIn[^1] with
            { Id = "import-fixture", Repository = "", DisplayName = "Fixture" };
        public IReadOnlyList<GgufModel> Imported { get; } = [Import];
        public static AppIdentity LoadIdentity() =>
            AppIdentity.Parse(File.ReadAllBytes(Path.Combine(AppContext.BaseDirectory, "identity.json")));

        private static async Task<bool> DriveLoadAsync(SettingsStore store, CancellationToken cancellationToken)
        {
            var pending = store.WaitForSettingsAsync(cancellationToken);
            while (!pending.IsCompleted)
            {
                Scenario.Current.Clock.Advance(TimeSpan.FromMilliseconds(250));
                await Task.Yield();
            }
            return await pending;
        }

        private WhisperJotServices(SynchronizationContext owner, DataFolderLock held, SettingsStore store)
        {
            _owner = owner;
            Assert.Same(owner, SynchronizationContext.Current);
            _held = held;
            Settings = store;
            var endpoints = Enum.GetValues<TranscriptionProvider>()
                .Where(p => !p.RunsOnThisPc() || HasLocalEngine)
                .ToDictionary(p => p, p => (ITranscriptionService)new Endpoint(this, p));
            var routing = new RoutingTranscriptionService(endpoints[TranscriptionProvider.Gemini], endpoints);
            Coordinator = new DictationCoordinator(owner, new DictationCoordinatorDependencies(
                () => _run.Capture, routing, _run.Inserter, Layout)
            {
                CurrentProvider = () => Settings.Current.TranscriptionProvider,
                Time = _run.Clock,
            });
            _run.Created = true;
        }

        private sealed class Endpoint(WhisperJotServices services, TranscriptionProvider provider) : ITranscriptionService
        {
            public Task<TranscriptionResult> TranscribeAsync(string path, TimeSpan duration, DictationContext context,
                CancellationToken cancellationToken)
            {
                services._run.Requests.Add(provider);
                if (!services.IsServiceReady(provider))
                {
                    throw new TranscriptionException(provider.RunsOnThisPc()
                        ? TranscriptionErrorKind.LocalModel : TranscriptionErrorKind.Auth);
                }
                return Task.FromResult(new TranscriptionResult("spoken", "spoken", "fixture"));
            }
        }

        public bool IsInstalled(GgufModel model) => _run.Installed || model.IsImported;

        public async Task DownloadAsync(GgufModel model, IProgress<double> progress, CancellationToken token)
        {
            _run.Downloads.Add(model.Id);
            progress.Report(0.25);
            await Task.Yield();
            if (_run.RefuseDownload) { throw new GgufInstallException("scripted refusal"); }
            _run.Installed = true;
            progress.Report(1);
        }

        private Task ArmHookAsync()
        {
            _run.Started = true;
            _run.Chosen = Settings.Current.TranscriptionProvider;
            _run.Ready = IsServiceReady(_run.Chosen);
            _run.Model = ChosenLocalModel(_run.Chosen)?.Id;
            return Task.CompletedTask;
        }

        private async Task InterruptAsync(int presses, CancellationToken cancellationToken)
        {
            void Deliver()
            {
                for (int i = 0; i < presses; i++) { ProbeConsole.Interrupt(); }
            }

            if (_run.InlineInterrupt) { Deliver(); }
            else { await Task.Run(Deliver, CancellationToken.None); }

            // A completed worker can resume inline with the interrupt still
            // queued. Yield posts this check behind it on the production FIFO
            // (Microsoft Learn, await and Task.Yield, 2026-12-31).
            Assert.Same(_owner, SynchronizationContext.Current);
            await Task.Yield();
            Assert.Same(_owner, SynchronizationContext.Current);
            Assert.True(cancellationToken.IsCancellationRequested);
            Assert.True(_run.QueueStopping);
            Assert.False(_run.Disposed);
        }

        private async Task DuringRecoveryAsync(CancellationToken cancellationToken)
        {
            Assert.True(_run.Started);
            // StartAsync arms the hook before waiting for recovery. H and
            // U are press and release. Q delivers Ctrl+C. S ends that wait.
            var phases = _run.Timeline.Split('S');
            foreach (char action in phases[0])
            {
                if (action == 'Q')
                {
                    await InterruptAsync(1, cancellationToken);
                    if (_run.LateTimeout) { throw new TranscriptionException(TranscriptionErrorKind.Timeout); }
                }
                else
                {
                    Input(action);
                }
                await Task.Yield();
            }
            if (!phases[0].Contains('Q') && !_run.InterruptDrain)
            {
                // Once startup has returned, let the quit continuation
                // run before delivering any subsequent hotkey messages.
                int index = 0;
                void Next(object? state)
                {
                    char action = phases[1][index++];
                    if (action == 'Q')
                    {
                        ProbeConsole.Interrupt();
                        return;
                    }
                    Input(action);
                    _owner.Post(Next, null);
                }
                _owner.Post(Next, null);
            }
        }

        private async Task DuringDrainAsync(CancellationToken cancellationToken)
        {
            _run.DrainStarted = true;
            if (_run.InterruptDrain)
            {
                await InterruptAsync(2, cancellationToken);
            }
            await Task.Yield();
        }

        private void Input(char action)
        {
            Assert.Same(_owner, SynchronizationContext.Current);
            switch (action)
            {
                case 'H':
                    _run.Accepted = Coordinator.Handle(HotkeyIntent.Begin, 1);
                    if (_run.Accepted == true)
                    {
                        _owner.Post(_ =>
                        {
                            Assert.True(_run.Capture.Started);
                            _run.Folder = Coordinator.ActiveSessionFolder!;
                            var pcm = new byte[32_000];
                            Array.Fill(pcm, (byte)7);
                            File.WriteAllBytes(FileLayout.AudioPcm(_run.Folder), pcm);
                        }, null);
                    }
                    break;
                case 'U':
                    Coordinator.Handle(HotkeyIntent.Finalize, 1);
                    break;
                case 'L':
                    Coordinator.Handle(HotkeyIntent.LockIn, 1);
                    break;
                default: throw new InvalidOperationException($"unknown input {action}");
            }
        }

    }
}
