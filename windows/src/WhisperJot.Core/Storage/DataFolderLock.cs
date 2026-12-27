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

namespace WhisperJot.Core.Storage;

/// <summary>
/// Says one process owns a data folder. Two would each take the other's live
/// session for an interrupted one and upload it, keep their own copy of the
/// settings with the last writer winning, and race on the same temp files.
/// The app and the headless harness share a folder when the app runs
/// unpackaged, so this is not only a matter of single-instancing the app.
/// </summary>
/// <remarks>
/// The lock is a file held open with no sharing: Windows refuses a second open
/// outright, and .NET takes an advisory lock for the same request elsewhere.
/// The OS drops it when the process dies, so a crash never leaves the folder
/// locked.
/// </remarks>
public sealed class DataFolderLock : IDisposable
{
    private readonly FileStream _held;
    private readonly Lock _gate = new();
    private bool _released;

    // Serialize only the local commit with release, never the network wait.
    // System.Threading.Lock, .NET 10 reference checked 2026-12-27.
    internal bool WhileHeld(Func<bool> commit)
    {
        lock (_gate)
        {
            return !_released && commit();
        }
    }

    private DataFolderLock(FileStream held) => _held = held;

    /// <summary>The lock on <paramref name="layout"/>'s folder, or null when another process has it.</summary>
    public static DataFolderLock? TryAcquire(FileLayout layout)
    {
        ArgumentNullException.ThrowIfNull(layout);
        Directory.CreateDirectory(layout.Root);
        try
        {
            return layout.Owner = new DataFolderLock(new FileStream(layout.LockFile, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None));
        }
        catch (IOException)
        {
            return null;
        }
    }

    /// <inheritdoc/>
    public void Dispose()
    {
        lock (_gate)
        {
            _released = true;
            _held.Dispose();
        }
    }
}

/// <summary>Another process is already using the app's data folder.</summary>
public sealed class DataFolderInUseException : IOException
{
    /// <summary>Creates the exception for <paramref name="folder"/>.</summary>
    public DataFolderInUseException(string folder)
        : base($"Another copy of the app (or its headless harness) is already using {folder}. Quit it first.")
    {
    }

    /// <summary>Creates the exception.</summary>
    public DataFolderInUseException()
    {
    }

    /// <summary>Creates the exception with a message and its cause.</summary>
    public DataFolderInUseException(string message, Exception innerException)
        : base(message, innerException)
    {
    }
}
