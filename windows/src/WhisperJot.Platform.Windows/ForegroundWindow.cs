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

using System.Diagnostics;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.Security;
using Windows.Win32.System.Threading;
using WhisperJot.Core.Insertion;
using WhisperJot.Core.Session;

namespace WhisperJot.Platform.Windows;

/// <summary>The foreground window and the process behind it.</summary>
public sealed class ForegroundWindow : IForegroundWindow
{
    private static readonly bool s_selfElevated = IsElevated(Environment.ProcessId) ?? false;

    /// <inheritdoc/>
    public int? ProcessId => ForegroundProcessId();

    /// <inheritdoc/>
    /// <remarks>
    /// User Interface Privilege Isolation drops input sent from a less
    /// privileged process to an elevated one, without an error. When the target's
    /// elevation cannot even be queried, it is treated as elevated: the clipboard
    /// fallback is safe, a silently dropped paste is not.
    /// </remarks>
    public bool AcceptsSyntheticInput =>
        s_selfElevated || ForegroundProcessId() is not int pid || IsElevated(pid) == false;

    /// <summary>The app the user is dictating into, captured at key-down.</summary>
    public static DictationContext CaptureContext()
    {
        if (ForegroundProcessId() is not int pid)
        {
            return DictationContext.Empty;
        }
        var path = ImagePath(pid);
        // The lowercased name is a lookup key (quirks, history), never a security decision.
#pragma warning disable CA1308
        return new DictationContext(
            TargetProcessName: path is null ? null : Path.GetFileNameWithoutExtension(path).ToLowerInvariant(),
            TargetAppName: path is null ? null : DisplayName(path),
            TargetProcessId: pid);
#pragma warning restore CA1308
    }

    private static unsafe int? ForegroundProcessId()
    {
        var window = PInvoke.GetForegroundWindow();
        if (window.IsNull)
        {
            return null; // the secure desktop, or nothing has focus
        }
        uint pid;
        return PInvoke.GetWindowThreadProcessId(window, &pid) == 0 || pid == 0 ? null : (int)pid;
    }

    /// <summary>Whether <paramref name="pid"/> runs elevated, or null when its token cannot be read.</summary>
    private static unsafe bool? IsElevated(int pid)
    {
        var process = PInvoke.OpenProcess(PROCESS_ACCESS_RIGHTS.PROCESS_QUERY_LIMITED_INFORMATION, false, (uint)pid);
        if (process.IsNull)
        {
            return null;
        }
        try
        {
            HANDLE token;
            if (!PInvoke.OpenProcessToken(process, TOKEN_ACCESS_MASK.TOKEN_QUERY, &token))
            {
                return null;
            }
            try
            {
                TOKEN_ELEVATION elevation;
                uint length;
                return PInvoke.GetTokenInformation(
                    token, TOKEN_INFORMATION_CLASS.TokenElevation, &elevation, (uint)sizeof(TOKEN_ELEVATION), &length)
                    ? elevation.TokenIsElevated != 0
                    : null;
            }
            finally
            {
                PInvoke.CloseHandle(token);
            }
        }
        finally
        {
            PInvoke.CloseHandle(process);
        }
    }

    private static unsafe string? ImagePath(int pid)
    {
        var process = PInvoke.OpenProcess(PROCESS_ACCESS_RIGHTS.PROCESS_QUERY_LIMITED_INFORMATION, false, (uint)pid);
        if (process.IsNull)
        {
            return null;
        }
        try
        {
            Span<char> buffer = stackalloc char[1024];
            fixed (char* pointer = buffer)
            {
                var size = (uint)buffer.Length;
                return PInvoke.QueryFullProcessImageName(process, PROCESS_NAME_FORMAT.PROCESS_NAME_WIN32, pointer, &size)
                    ? new string(pointer, 0, (int)size)
                    : null;
            }
        }
        finally
        {
            PInvoke.CloseHandle(process);
        }
    }

    /// <summary>The app's own name ("Microsoft Outlook"), falling back to the file name.</summary>
    private static string DisplayName(string path)
    {
        try
        {
            var description = FileVersionInfo.GetVersionInfo(path).FileDescription;
            return string.IsNullOrWhiteSpace(description) ? Path.GetFileNameWithoutExtension(path) : description.Trim();
        }
        catch (FileNotFoundException)
        {
            return Path.GetFileNameWithoutExtension(path);
        }
    }
}
