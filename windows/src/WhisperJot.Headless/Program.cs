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

using System.Text;
using Microsoft.Extensions.Logging;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Secrets;
using WhisperJot.Core.Session;
using WhisperJot.Headless;
using WhisperJot.Platform.Windows;

const string Usage = """
    whisperjot-headless              dictate: hold the dictation key, speak, release
    whisperjot-headless key <name>   save an API key (gemini, openai) in Credential Manager
    whisperjot-headless --verbose    dictate, with debug logging
    """;

if (args is ["key", var name])
{
    return SaveKey(name);
}
if (args is not ([] or ["--verbose"]))
{
    Console.Error.WriteLine(Usage);
    return 2;
}

using var loggers = new StderrLoggerFactory(args is ["--verbose"] ? LogLevel.Debug : LogLevel.Information);
using var owner = new SerialSynchronizationContext();
var exitCode = 0;
owner.Run(async () =>
{
    await using var services = WhisperJotServices.Create(owner, loggers);
    if (!services.Secrets.Has(SecretAccount.Gemini) && !services.Secrets.Has(SecretAccount.OpenAI))
    {
        await Console.Error.WriteLineAsync("No API key yet. Save one first: whisperjot-headless key gemini");
        exitCode = 1;
        return;
    }

    var quit = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    Console.CancelKeyPress += (_, e) =>
    {
        e.Cancel = true; // finish the recording on disk before exiting
        quit.TrySetResult();
    };
    services.Coordinator.Changed += (_, _) => Report(services.Coordinator);

    await services.StartAsync();
    Console.WriteLine($"{services.Identity.DisplayName}: hold {services.Settings.Current.HotkeyKey.DisplayName()} to dictate, " +
        $"tap Space while holding for hands-free, Esc to cancel. Ctrl+C quits.");
    Console.WriteLine($"Data: {services.Layout.Root}");
    await quit.Task;
    Console.WriteLine("Saving any recording in progress…");
});
return exitCode;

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
    using var loggers = new StderrLoggerFactory(LogLevel.Warning);
    using var owner = new SerialSynchronizationContext();
    owner.Run(async () =>
    {
        await using var services = WhisperJotServices.Create(owner, loggers);
        services.Secrets.Save(chosen, secret);
    });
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
