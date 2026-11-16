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

    // Writer task only.
    [System.Diagnostics.CodeAnalysis.SuppressMessage("Usage", "CA2213:Disposable fields should be disposed",
        Justification = "The writer task owns it and closes it when the channel completes, which Dispose triggers and waits for.")]
    private StreamWriter? _file;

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

    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "The log's only writer: if it died, the unbounded queue would grow for the rest of the run and every later line would be lost.")]
    private async Task WriteLoopAsync()
    {
        try
        {
            await foreach (var line in _lines.Reader.ReadAllAsync())
            {
                try
                {
                    if (_file is null || _file.BaseStream.Length >= MaxFileBytes)
                    {
                        await CloseFileAsync();
                        _file = OpenFile();
                    }
                    await _file.WriteAsync(line);
                    // Flushed per line: the log matters most when the app is about to die.
                    await _file.FlushAsync();
                }
                catch (Exception)
                {
                    // A full or locked disk, or anything else the file throws,
                    // loses this line, never the app; the next line reopens.
                    await CloseFileAsync();
                }
            }
        }
        finally
        {
            await CloseFileAsync();
        }
    }

    /// <summary>Opens the log for appending, first rolling it to .1 when it is full.</summary>
    private StreamWriter OpenFile()
    {
        var existing = new FileInfo(_path);
        if (existing.Exists && existing.Length >= MaxFileBytes)
        {
            File.Move(_path, _path + ".1", overwrite: true);
        }
        var stream = new FileStream(_path, FileMode.Append, FileAccess.Write, FileShare.Read | FileShare.Delete);
        return new StreamWriter(stream, new UTF8Encoding(encoderShouldEmitUTF8Identifier: false));
    }

    private async Task CloseFileAsync()
    {
        if (_file is not { } file)
        {
            return;
        }
        _file = null;
        try
        {
            await file.DisposeAsync();
        }
        catch (IOException)
        {
            // The final flush failed; those lines are lost, nothing else.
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
                // Where it was thrown, for the failures worth fixing. Core puts no
                // transcript or key in an exception, so the frames are code only.
                if (logLevel >= LogLevel.Error)
                {
                    AppendStack(line, exception);
                }
            }
            factory._lines.Writer.TryWrite(line.AppendLine().ToString());
        }

        private static void AppendStack(StringBuilder line, Exception exception)
        {
            for (var current = exception; current is not null; current = current.InnerException)
            {
                if (!ReferenceEquals(current, exception))
                {
                    line.AppendLine().Append("  caused by ").Append(current.GetType().Name).Append(": ").Append(current.Message);
                }
                if (current.StackTrace is { } stack)
                {
                    line.AppendLine().Append(stack);
                }
            }
        }
    }
}
