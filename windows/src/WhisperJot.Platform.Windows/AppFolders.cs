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

using Windows.Win32;
using Windows.Win32.Foundation;
using WhisperJot.Core.Identity;

namespace WhisperJot.Platform.Windows;

/// <summary>Where the app keeps its data on this PC.</summary>
public static class AppFolders
{
    /// <summary>Whether the app runs with package identity (installed from its MSIX).</summary>
    public static unsafe bool IsPackaged
    {
        get
        {
            uint length = 0;
            return PInvoke.GetCurrentPackageFullName(&length, default) != WIN32_ERROR.APPMODEL_ERROR_NO_PACKAGE;
        }
    }

    /// <summary>
    /// The data root: recordings, History, settings. Local, never roaming: audio
    /// does not belong in a profile that syncs. A packaged app uses its package's
    /// LocalState, because Windows redirects a packaged app's AppData writes
    /// there anyway, and uninstalling then removes everything.
    /// </summary>
    public static string DataRoot(AppIdentity identity) => IsPackaged
        ? global::Windows.Storage.ApplicationData.Current.LocalFolder.Path
        : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), identity.StorageFolderName);
}
