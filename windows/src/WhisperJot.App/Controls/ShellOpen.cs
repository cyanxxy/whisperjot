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
using System.Diagnostics;
using System.Diagnostics.CodeAnalysis;

namespace WhisperJot.App.Controls;

/// <summary>Opens a file or folder with whatever Windows opens it with.</summary>
internal static class ShellOpen
{
    /// <summary>False when nothing opens it, with why.</summary>
    public static bool TryOpen(string path, [NotNullWhen(false)] out string? problem)
    {
        try
        {
            Process.Start(new ProcessStartInfo { FileName = path, UseShellExecute = true })?.Dispose();
            problem = null;
            return true;
        }
        catch (Exception e) when (e is Win32Exception or FileNotFoundException)
        {
            problem = e.Message;
            return false;
        }
    }
}
