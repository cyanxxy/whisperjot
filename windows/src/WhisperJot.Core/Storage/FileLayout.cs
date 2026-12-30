// Copyright 2026 Google LLC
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

namespace WhisperJot.Core.Storage;

/// <summary>
/// Where a session's files live. The root is injected (the platform layer
/// resolves the app's local data folder), so tests always run in a temp folder:
/// the macOS suite once wrote failed sessions into the user's real History.
/// </summary>
/// <remarks>
/// Each session folder holds <c>audio.pcm</c> (the master: header-less 16 kHz
/// mono s16le, so a killed process still leaves a valid file) and
/// <c>meta.json</c> (the truth the History index is rebuilt from).
/// </remarks>
public sealed class FileLayout
{
    /// <summary>Bytes per second of the master recording: 16,000 samples × 2 bytes.</summary>
    public const int PcmBytesPerSecond = 32_000;

    /// <summary>Sample rate of the master recording.</summary>
    public const int SampleRate = 16_000;

    /// <summary>Creates a layout rooted at <paramref name="root"/>.</summary>
    public FileLayout(string root)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(root);
        Root = Path.GetFullPath(root);
    }

    /// <summary>The app's data folder.</summary>
    public string Root { get; }

    internal DataFolderLock? Owner { get; set; }

    /// <summary>One sub-folder per session.</summary>
    public string RecordingsRoot => Path.Combine(Root, "recordings");

    /// <summary>
    /// Session folders on their way out: moved here in one step, then deleted,
    /// so a delete that stops half-way never leaves a partial session among the
    /// recordings.
    /// </summary>
    public string RemovedRoot => Path.Combine(Root, "removed");

    /// <summary>Held open by the process that owns this folder (see <see cref="DataFolderLock"/>).</summary>
    public string LockFile => Path.Combine(Root, "in-use.lock");

    /// <summary>The History index, rebuildable from the session folders.</summary>
    public string HistoryDatabase => Path.Combine(Root, "history.sqlite");

    /// <summary>
    /// Creates (if needed) and returns a session folder. The name is
    /// timestamp-prefixed so it sorts in Explorer: <c>yyyyMMdd-HHmmss-XXXXXXXX</c>.
    /// </summary>
    public string MakeSessionFolder(Guid id, DateTimeOffset now)
    {
        var stamp = now.ToLocalTime().ToString("yyyyMMdd-HHmmss", CultureInfo.InvariantCulture);
        var shortId = id.ToString("N", CultureInfo.InvariantCulture)[..8].ToUpperInvariant();
        var folder = Path.Combine(RecordingsRoot, $"{stamp}-{shortId}");
        Directory.CreateDirectory(folder);
        return folder;
    }

    /// <summary>The master recording in <paramref name="folder"/>.</summary>
    public static string AudioPcm(string folder) => Path.Combine(folder, "audio.pcm");

    /// <summary>True for a complete PCM sample, false if empty or missing, null when inaccessible.</summary>
    public static bool? HasAudio(string folder)
    {
        // File.Exists also returns false for access errors. A temporary refusal
        // must not mark a recording purged (Microsoft Learn, FileInfo.Length, 2026-12-30).
        try
        {
            return new FileInfo(AudioPcm(folder)).Length >= sizeof(short);
        }
        catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException)
        {
            return false;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            return null;
        }
    }

    /// <summary>The session's metadata in <paramref name="folder"/>.</summary>
    public static string MetaJson(string folder) => Path.Combine(folder, "meta.json");

    /// <summary>
    /// Duration from the master's size, for crash-recovered sessions whose
    /// meta never got one. Null when there is no audio.
    /// </summary>
    public static TimeSpan? EstimatedDuration(string pcmPath)
    {
        var file = new FileInfo(pcmPath);
        if (!file.Exists || file.Length < 2)
        {
            return null;
        }
        return TimeSpan.FromSeconds((double)file.Length / PcmBytesPerSecond);
    }
}
