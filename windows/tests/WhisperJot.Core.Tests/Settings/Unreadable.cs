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

namespace WhisperJot.Core.Tests.Settings;

/// <summary>
/// Makes a file unreadable until disposed, the way a scanner or backup agent
/// does: on Windows by holding it open with no sharing, elsewhere by removing
/// read permission (Unix has no mandatory locks).
/// </summary>
internal sealed class Unreadable : IDisposable
{
    private readonly string _path;
    private readonly FileStream? _held;
    private readonly UnixFileMode _mode;

    private Unreadable(string path)
    {
        _path = path;
        if (OperatingSystem.IsWindows())
        {
            _held = new FileStream(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None);
        }
        else
        {
            _mode = File.GetUnixFileMode(path);
            File.SetUnixFileMode(path, UnixFileMode.None);
        }
    }

    public static Unreadable Hold(string path) => new(path);

    public void Dispose()
    {
        if (_held is not null)
        {
            _held.Dispose();
        }
        else if (!OperatingSystem.IsWindows())
        {
            File.SetUnixFileMode(_path, _mode);
        }
    }
}
