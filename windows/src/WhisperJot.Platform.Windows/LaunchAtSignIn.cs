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

using global::Windows.ApplicationModel;
using Microsoft.Win32;
using WhisperJot.Core.Identity;

namespace WhisperJot.Platform.Windows;

/// <summary>
/// Starting the app when the user signs in. An installed (packaged) app uses
/// its declared StartupTask, which the user also controls in Task Manager and
/// Settings › Apps › Startup; an unpackaged build uses the per-user Run key.
/// </summary>
public sealed class LaunchAtSignIn(AppIdentity identity)
{
    /// <summary>The StartupTask id declared in Package.appxmanifest.</summary>
    public const string TaskId = "WhisperJotStartup";

    private const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";

    /// <summary>Whether the app starts at sign-in.</summary>
    public async Task<bool> IsEnabledAsync()
    {
        if (AppFolders.IsPackaged)
        {
            var task = await StartupTask.GetAsync(TaskId);
            return task.State is StartupTaskState.Enabled or StartupTaskState.EnabledByPolicy;
        }
        using var key = Registry.CurrentUser.OpenSubKey(RunKey);
        return key?.GetValue(identity.DisplayName) is string;
    }

    /// <summary>
    /// Turns starting at sign-in on or off and returns the resulting state. It
    /// can stay off: when the user (or policy) turned it off in Windows, only
    /// they can turn it back on there.
    /// </summary>
    public async Task<bool> SetAsync(bool enabled)
    {
        if (AppFolders.IsPackaged)
        {
            var task = await StartupTask.GetAsync(TaskId);
            if (enabled)
            {
                return await task.RequestEnableAsync() is StartupTaskState.Enabled or StartupTaskState.EnabledByPolicy;
            }
            task.Disable();
            return false;
        }
        using var key = Registry.CurrentUser.CreateSubKey(RunKey);
        if (enabled && Environment.ProcessPath is { } exe)
        {
            key.SetValue(identity.DisplayName, $"\"{exe}\"");
            return true;
        }
        key.DeleteValue(identity.DisplayName, throwOnMissingValue: false);
        return false;
    }
}
