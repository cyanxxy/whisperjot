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
using System.Text;
using System.Threading.Channels;
using Microsoft.Extensions.Logging;

namespace WhisperJot.Platform.Windows;

/// <summary>
/// The app's diagnostic log: a local, size-capped text file in the data folder
/// (the counterpart of the macOS unified log). Nothing is uploaded. Core never
/// logs transcript text or keys, so the file holds codes, states and timings.
/// </summary>
/// <remarks>
/// Lines are written by one background task, so logging never blocks the UI
/// thread or the audio threads. The file rolls at <see cref="MaxFileBytes"/>,
/// keeping one previous file.
/// </remarks>
public sealed class FileLoggerFactory : ILoggerFactory
{
    /// <summary>Roll the log over at this size.</summary>
    public const long MaxFileBytes = 1024 * 1024;

    private readonly Channel<string> _lines = Channel.CreateUnbounded<string>(new UnboundedChannelOptions { SingleReader = true });
    private readonly string _path;
    private readonly LogLevel _minimum;
    private readonly Task _writer;

    /// <summary>Writes to <c>{folder}\logs\whisperjot.log</c>.</summary>
    public FileLoggerFactory(string folder, LogLevel minimum = LogLevel.Information)
    {
        var logs = Path.Combine(folder, "logs");
        Directory.CreateDirectory(logs);
        _path = Path.Combine(logs, "whisperjot.log");
        _minimum = minimum;
        _writer = Task.Run(WriteLoopAsync);
    }

    /// <summary>The current log file, for a "Show log" command.</summary>
    public string LogFile => _path;

    /// <inheritdoc/>
    public ILogger CreateLogger(string categoryName) =>
        new FileLogger(this, categoryName[(categoryName.LastIndexOf('.') + 1)..]);

    /// <inheritdoc/>
    public void AddProvider(ILoggerProvider provider) => throw new NotSupportedException("The file logger has no providers.");

    /// <summary>Flushes what is queued and closes the file.</summary>
    public void Dispose()
    {
        _lines.Writer.TryComplete();
        _writer.Wait(TimeSpan.FromSeconds(2));
    }

    private async Task WriteLoopAsync()
    {
        await foreach (var line in _lines.Reader.ReadAllAsync())
        {
            try
            {
                RollIfFull();
                await File.AppendAllTextAsync(_path, line, Encoding.UTF8);
            }
            catch (IOException)
            {
                // A full or locked disk loses diagnostics, never the app.
            }
        }
    }

    private void RollIfFull()
    {
        var file = new FileInfo(_path);
        if (file.Exists && file.Length >= MaxFileBytes)
        {
            File.Move(_path, _path + ".1", overwrite: true);
        }
    }

    private sealed class FileLogger(FileLoggerFactory factory, string category) : ILogger
    {
        public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;

        public bool IsEnabled(LogLevel logLevel) => logLevel >= factory._minimum && logLevel != LogLevel.None;

        public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter)
        {
            if (!IsEnabled(logLevel))
            {
                return;
            }
            var line = new StringBuilder()
                .Append(DateTimeOffset.Now.ToString("yyyy-MM-dd HH:mm:ss.fff", CultureInfo.InvariantCulture))
                .Append(' ').Append(logLevel.ToString()[..4].ToUpperInvariant())
                .Append(' ').Append(category).Append(": ").Append(formatter(state, exception));
            if (exception is not null)
            {
                line.Append(" — ").Append(exception.GetType().Name).Append(": ").Append(exception.Message)
                    .Append(" (0x").Append(exception.HResult.ToString("X8", CultureInfo.InvariantCulture)).Append(')');
            }
            factory._lines.Writer.TryWrite(line.AppendLine().ToString());
        }
    }
}
