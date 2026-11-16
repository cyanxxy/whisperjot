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

using Microsoft.Extensions.Logging;

namespace WhisperJot.Platform.Windows;

/// <summary>
/// Writes the last words of a process that is about to die. The hook, the
/// capture and the session-events threads are raw threads: an exception that
/// escapes one ends the process at once, and without this the log simply
/// stopped, with nothing to say why the app was gone.
/// </summary>
public static partial class CrashLog
{
    /// <summary>Installs the process-wide handlers. Call once, as early as the log exists.</summary>
    /// <param name="logger">Where the crash goes.</param>
    /// <param name="flush">Writes out what is queued; the process ends when the handler returns.</param>
    public static void Install(ILogger logger, Action flush)
    {
        ArgumentNullException.ThrowIfNull(logger);
        ArgumentNullException.ThrowIfNull(flush);
        AppDomain.CurrentDomain.UnhandledException += (_, e) =>
        {
            Log.Crashed(logger, e.ExceptionObject as Exception, e.ExceptionObject.GetType().Name);
            flush();
        };
        // A fire-and-forget task that faulted: not fatal, but a step that never
        // reached its terminal state, which is worth a line.
        TaskScheduler.UnobservedTaskException += (_, e) =>
        {
            Log.Unobserved(logger, e.Exception);
            e.SetObserved();
        };
    }

    private static partial class Log
    {
        [LoggerMessage(Level = LogLevel.Critical, Message = "Unhandled {Type}: the process is ending")]
        public static partial void Crashed(ILogger logger, Exception? exception, string type);

        [LoggerMessage(Level = LogLevel.Error, Message = "A background task failed and nobody observed it")]
        public static partial void Unobserved(ILogger logger, Exception exception);
    }
}
