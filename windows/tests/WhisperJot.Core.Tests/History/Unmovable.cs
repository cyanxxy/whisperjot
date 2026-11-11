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
/// Windows by holding its meta.json open, the way a scanner does; elsewhere
/// by making the folder's parent read-only (Unix allows renaming a folder
/// whose files are open).
/// </summary>
internal sealed class Unmovable : IDisposable
{
    private readonly FileStream? _held;
    private readonly string? _parent;
    private readonly UnixFileMode _mode;

    private Unmovable(string folder)
    {
        if (OperatingSystem.IsWindows())
        {
            _held = new FileStream(Path.Combine(folder, "meta.json"), FileMode.Open, FileAccess.Read, FileShare.Read);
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
        if (_parent is not null && !OperatingSystem.IsWindows())
        {
            File.SetUnixFileMode(_parent, _mode);
        }
    }
}
