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

namespace WhisperJot.Core.Tests.History;

/// <summary>
/// Keeps a session folder from being moved or deleted until disposed: on
/// Windows by holding a file in it open, the way a scanner does; elsewhere
/// by making the folder's parent read-only (Unix allows renaming a folder
/// whose files are open).
/// </summary>
/// <remarks>
/// The held file is one of its own, not meta.json: Windows also refuses to
/// replace an open file, and the code under test writes meta.json while the
/// folder is stuck.
/// </remarks>
internal sealed class Unmovable : IDisposable
{
    private readonly FileStream? _held;
    private readonly string? _heldPath;
    private readonly string? _parent;
    private readonly UnixFileMode _mode;

    private Unmovable(string folder)
    {
        if (OperatingSystem.IsWindows())
        {
            _heldPath = Path.Combine(folder, "held-by-scanner");
            _held = new FileStream(_heldPath, FileMode.Create, FileAccess.ReadWrite, FileShare.Read);
        }
        else
        {
            _parent = Path.GetDirectoryName(Path.TrimEndingDirectorySeparator(folder))!;
            _mode = File.GetUnixFileMode(_parent);
            File.SetUnixFileMode(_parent, UnixFileMode.UserRead | UnixFileMode.UserExecute);
        }
    }

    public static Unmovable Hold(string folder) => new(folder);

    public void Dispose()
    {
        _held?.Dispose();
        if (_heldPath is not null)
        {
            File.Delete(_heldPath);
        }
        if (_parent is not null && !OperatingSystem.IsWindows())
        {
            File.SetUnixFileMode(_parent, _mode);
        }
    }
}
