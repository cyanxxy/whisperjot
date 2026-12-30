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
using System.Text;
using Microsoft.Extensions.Logging;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Secrets;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription.Gguf;
using WhisperJot.Headless;
using WhisperJot.Platform.Windows;

const string Usage = """
    whisperjot-headless              dictate: hold the dictation key, speak, release
    whisperjot-headless key <name>   save an API key (gemini, openai) in Credential Manager
    whisperjot-headless parakeet     dictate with Parakeet on this PC, downloading it first (740 MB, once)
    whisperjot-headless local        list the models that run on this PC
    whisperjot-headless local <id>   dictate with one of them, downloading it first
    whisperjot-headless --verbose    dictate, with debug logging
    """;

if (args is ["key", var name])
{
    try
    {
        return SaveKey(name);
    }
    catch (Exception error) when (error is Win32Exception or ArgumentException)
    {
        Console.Error.WriteLine("Could not save this key in Windows Credential Manager.");
        return 1;
    }
}
if (args is not ([] or ["--verbose"] or ["parakeet"] or ["local"] or ["local", _]))
{
    Console.Error.WriteLine(Usage);
    return 2;
}

using var loggers = new StderrLoggerFactory(args is ["--verbose"] ? LogLevel.Debug : LogLevel.Information);
CrashLog.Install(loggers.CreateLogger("Crash"), flush: () => { }); // stderr is unbuffered
using var owner = new SerialSynchronizationContext();
var exitCode = 0;
owner.Run(async () =>
{
    await using var services = await OpenServicesAsync(CancellationToken.None);
    if (services is null)
    {
        exitCode = 1;
        return;
    }
    if (args is ["local"])
    {
        ListModels(services);
        return;
    }
    if (args is ["parakeet"] or ["local", _])
    {
        if (!WhisperJotServices.HasLocalEngine)
        {
            await Console.Error.WriteLineAsync(
                "This build has no on-device runtime (transcribe.dll). Build it first: ./scripts/build-transcribe.ps1");
            exitCode = 1;
            return;
        }
        var id = args is ["local", var named] ? named : ParakeetModel.V3.Id;
        if (LocalModels.BuiltIn.Concat(services.Imported).FirstOrDefault(m => m.Id == id) is not { } model)
        {
            await Console.Error.WriteLineAsync($"No model is called {id}.");
            ListModels(services);
            exitCode = 2;
            return;
        }
        if (!await DownloadAsync(services, model))
        {
            exitCode = 1;
            return;
        }
        services.Settings.Update(s => LocalModels.Choose(s, model));
    }
    else
    {
        var provider = services.Settings.Current.TranscriptionProvider;
        try
        {
            if (!services.IsServiceReady(provider))
            {
                await Console.Error.WriteLineAsync(provider switch
                {
                    TranscriptionProvider.Gemini => "Save a Gemini key with whisperjot-headless key gemini.",
                    TranscriptionProvider.OpenAI => "Save an OpenAI key with whisperjot-headless key openai.",
                    _ => "The selected service needs setup. Check its API key, Azure resource or local model in Settings.",
                });
                exitCode = 1;
                return;
            }
        }
        catch (Win32Exception)
        {
            await Console.Error.WriteLineAsync("Could not read the selected key from Windows Credential Manager.");
            exitCode = 1;
            return;
        }
    }

    var quit = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    Task? shutdown = null;
    // CancelKeyPress runs on a pool thread (Microsoft Learn, 2026-12-30).
    // Start disposal on the owner immediately, even during startup recovery.
    ConsoleCancelEventHandler interrupt = (_, e) =>
    {
        e.Cancel = true;
        owner.Post(_ =>
        {
            if (quit.TrySetResult())
            {
                Console.WriteLine("Saving any recording in progress…");
                shutdown = services.DisposeAsync().AsTask();
            }
        }, null);
    };
    Console.CancelKeyPress += interrupt;
    services.Coordinator.Changed += (_, _) => Report(services.Coordinator);
    try
    {
        await services.StartAsync();
        Console.WriteLine($"{services.Identity.DisplayName}: hold {services.Settings.Current.HotkeyKey.DisplayName()} to dictate, " +
            $"tap Space while holding for hands-free, Esc to cancel. Ctrl+C quits.");
        Console.WriteLine($"Data: {services.Layout.Root}");
        await quit.Task;
    }
    catch (OperationCanceledException) when (quit.Task.IsCompleted)
    {
        // The quit handler cancelled startup.
    }
    finally
    {
        if (shutdown is not null)
        {
            await shutdown;
        }
        Console.CancelKeyPress -= interrupt;
    }
});
return exitCode;

async Task<WhisperJotServices?> OpenServicesAsync(CancellationToken cancellationToken)
{
    try
    {
        return await WhisperJotServices.CreateAsync(owner, loggers, cancellationToken);
    }
    catch (IOException e)
    {
        await Console.Error.WriteLineAsync(e.Message);
        return null;
    }
}

static void Report(DictationCoordinator coordinator)
{
    // Only the transitions; the meter would flood the console.
    var line = coordinator.State switch
    {
        DictationState.Recording { Locked: true } => "● Recording (hands-free)",
        DictationState.Recording => "● Recording",
        DictationState.Transcribing => "… Transcribing",
        DictationState.Done done => $"✓ {done.Outcome}",
        DictationState.Failed failed => $"✗ {failed.Failure}",
        DictationState.Cancelled => "○ Cancelled",
        _ => null,
    };
    if (line is not null && line != s_lastLine)
    {
        Console.WriteLine(coordinator.CoachingHint is { } hint ? $"{line} — {hint}" : line);
        s_lastLine = line;
    }
}

static void ListModels(WhisperJotServices services)
{
    foreach (var (model, badge) in LocalModelAdvice.Picker(services.DictationLanguage, services.Imported))
    {
        var notes = string.Join(", ", new[] { badge?.Label(), services.IsInstalled(model) ? "on this PC" : null }.OfType<string>());
        Console.WriteLine($"{model.Id,-32} {model.DisplayName} — {model.Summary}{(notes.Length > 0 ? $" ({notes})" : "")}");
    }
}

static async Task<bool> DownloadAsync(WhisperJotServices services, GgufModel model)
{
    if (services.IsInstalled(model))
    {
        return true;
    }
    Console.WriteLine($"Downloading {model.DisplayName} from huggingface.co…");
    var lastPercent = -1;
    var progress = new Progress<double>(fraction =>
    {
        var percent = (int)(fraction * 100);
        if (percent / 10 != lastPercent / 10)
        {
            Console.WriteLine($"  {percent}%");
            lastPercent = percent;
        }
    });
    try
    {
        await services.DownloadAsync(model, progress, CancellationToken.None);
        return true;
    }
    catch (GgufInstallException e)
    {
        await Console.Error.WriteLineAsync(e.Message);
        return false;
    }
}

static int SaveKey(string name)
{
    SecretAccount? account =
        name.Equals("gemini", StringComparison.OrdinalIgnoreCase) ? SecretAccount.Gemini
        : name.Equals("openai", StringComparison.OrdinalIgnoreCase) ? SecretAccount.OpenAI
        : null;
    if (account is not { } chosen)
    {
        Console.Error.WriteLine("Unknown key name. Use gemini or openai.");
        return 2;
    }
    Console.Write($"Paste your {chosen.Label()} and press Enter: ");
    var secret = ReadHidden();
    if (string.IsNullOrWhiteSpace(secret))
    {
        Console.Error.WriteLine("Nothing entered; no change.");
        return 1;
    }
    // Only the secret store: saving a key must work while the app is running.
    new CredentialManagerSecretStore(WhisperJotServices.LoadIdentity().SecretStoreService).Save(chosen, secret);
    Console.WriteLine("Saved in Windows Credential Manager.");
    return 0;
}

// Reads a line without echoing it, so a key never lands in the console's scrollback.
static string ReadHidden()
{
    var text = new StringBuilder();
    while (true)
    {
        var key = Console.ReadKey(intercept: true);
        if (key.Key == ConsoleKey.Enter)
        {
            Console.WriteLine();
            return text.ToString();
        }
        if (key.Key == ConsoleKey.Backspace)
        {
            if (text.Length > 0)
            {
                text.Length--;
            }
        }
        else if (!char.IsControl(key.KeyChar))
        {
            text.Append(key.KeyChar);
        }
    }
}

/// <summary>Holds the last status line, so repeated Changed events print once.</summary>
internal static partial class Program
{
    private static string? s_lastLine;
}
