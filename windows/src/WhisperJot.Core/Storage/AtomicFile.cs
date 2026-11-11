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
/// Replaces a file so that a crash or power loss leaves the old contents or the
/// new, never half of one and never a file of zeros.
/// </summary>
internal static class AtomicFile
{
    /// <summary>
    /// Writes <paramref name="bytes"/> to a temp file beside <paramref name="path"/>,
    /// flushes it to the disk, then renames it over <paramref name="path"/>.
    /// Throws <see cref="IOException"/> or <see cref="UnauthorizedAccessException"/>
    /// when the disk refuses.
    /// </summary>
    /// <remarks>
    /// The flush is the point. A rename is recorded in the file system's journal
    /// straight away, but the data it points at may still be in the cache: after
    /// a power loss NTFS and APFS can both show the new name over blocks that
    /// were never written.
    /// </remarks>
    public static void Write(string path, ReadOnlySpan<byte> bytes)
    {
        var temp = path + ".tmp";
        using (var stream = new FileStream(temp, FileMode.Create, FileAccess.Write, FileShare.None))
        {
            stream.Write(bytes);
            stream.Flush(flushToDisk: true);
        }
        File.Move(temp, path, overwrite: true);
    }
}
