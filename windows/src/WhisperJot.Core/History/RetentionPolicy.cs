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

using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using WhisperJot.Core.Storage;

namespace WhisperJot.Core.History;

/// <summary>
/// How long session audio is kept. Transcripts are kept until the user deletes
/// them; only audio expires, and never before a transcript exists.
/// </summary>
public sealed class RetentionPolicy
{
    /// <summary>The setting value that keeps audio forever.</summary>
    public const int KeepForever = 0;

    /// <summary>The setting value for "never keep audio": purge as soon as the words exist.</summary>
    public const int NeverKeep = -1;

    private readonly FileLayout _layout;
    private readonly TimeProvider _time;
    private readonly ILogger _logger;

    /// <summary>Creates the policy over <paramref name="layout"/>'s recordings.</summary>
    public RetentionPolicy(FileLayout layout, TimeProvider? time = null, ILogger<RetentionPolicy>? logger = null)
    {
        ArgumentNullException.ThrowIfNull(layout);
        _layout = layout;
        _time = time ?? TimeProvider.System;
        _logger = (ILogger?)logger ?? NullLogger.Instance;
    }

    /// <summary>
    /// "Never keep audio" for one session, the moment its transcript exists.
    /// Every path that finishes a session calls this (the coordinator, the
    /// retry drain, crash recovery), or rows finished in the background would
    /// keep their audio until the next sweep, which is not "never".
    /// </summary>
    /// <param name="meta">The session as it now stands.</param>
    /// <param name="folder">Its folder.</param>
    /// <param name="audioRetentionDays">The setting.</param>
    /// <param name="logger">Where a file that would not delete is reported.</param>
    public static void PurgeAudioIfNeverKeep(SessionMeta meta, string folder, int audioRetentionDays, ILogger logger)
    {
        ArgumentNullException.ThrowIfNull(meta);
        // The meta on disk must hold the words too, not only the one in memory:
        // if its final write was refused, the index has the only copy of the
        // transcript, and a later Retry needs the audio to make one again.
        if (audioRetentionDays < 0 && IsPurgeEligible(meta, audioRetentionDays)
            && SessionMetaFile.TryRead(folder) is { } onDisk && IsPurgeEligible(onDisk, audioRetentionDays))
        {
            DeleteAudio(folder, logger);
        }
    }

    /// <summary>
    /// Removes audio older than <paramref name="audioRetentionDays"/> days
    /// (0 keeps forever, negative purges everything eligible).
    /// </summary>
    /// <returns>How many audio files were removed.</returns>
    public int PurgeExpiredAudio(int audioRetentionDays) => PurgeExpiredAudio(audioRetentionDays, null);

    /// <summary>
    /// Removes expired audio under the setting as it is when the sweep runs,
    /// not when it was scheduled, and stops as soon as the setting changes: a
    /// queued "never keep" sweep must not remove audio recorded after the user
    /// chose to keep it. The change schedules its own sweep. As on macOS.
    /// </summary>
    /// <param name="currentDays">The setting now.</param>
    /// <returns>How many audio files were removed.</returns>
    public int PurgeExpiredAudio(Func<int> currentDays)
    {
        ArgumentNullException.ThrowIfNull(currentDays);
        return PurgeExpiredAudio(currentDays(), currentDays);
    }

    private int PurgeExpiredAudio(int audioRetentionDays, Func<int>? currentDays)
    {
        if (audioRetentionDays == KeepForever || !Directory.Exists(_layout.RecordingsRoot))
        {
            return 0;
        }
        var now = _time.GetUtcNow();
        var cutoff = audioRetentionDays < 0
            ? now.AddSeconds(60) // everything eligible, including just-finished sessions
            : now.AddDays(-audioRetentionDays);
        bool StillCurrent() => currentDays is null || currentDays() == audioRetentionDays;
        var purged = 0;
        foreach (var folder in Directory.EnumerateDirectories(_layout.RecordingsRoot))
        {
            if (!StillCurrent())
            {
                break;
            }
            // Transcript-less cancelled rows are retention-immune: their audio is
            // the only artifact (the ≥10 s keep rule preserved it precisely so
            // Retry works), and History advertises "audio kept".
            if (SessionMetaFile.TryRead(folder) is { } meta && meta.StartedAt < cutoff && IsPurgeEligible(meta, audioRetentionDays))
            {
                purged += DeleteAudio(folder, _logger, StillCurrent);
            }
        }
        if (purged > 0)
        {
            _logger.RetentionPurged(purged, audioRetentionDays);
        }
        return purged;
    }

    /// <summary>
    /// A partial transcript is not yet the transcript "never keep" waits for:
    /// the recording holds the only copy of the words it is missing, so it stays
    /// until a Retry hears the rest or the user deletes the row. A setting in
    /// days already gives the user that long, and expires it.
    /// </summary>
    private static bool IsPurgeEligible(SessionMeta meta, int audioRetentionDays) =>
        !(audioRetentionDays < 0 && meta.IsPartial)
        && (meta.RawTranscript is not null || meta.Status == SessionStatus.Silent);

    /// <summary>The master and any derived upload copy (audio.wav, audio.flac).</summary>
    private static int DeleteAudio(string folder, ILogger logger, Func<bool>? stillCurrent = null)
    {
        if (!Directory.Exists(folder))
        {
            return 0;
        }
        string[] files;
        try
        {
            files = Directory.GetFiles(folder, "audio.*");
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // Deleted or locked since the check: the next sweep looks again.
            logger.RemoveFailed(Path.GetFileName(folder), e);
            return 0;
        }
        var deleted = 0;
        foreach (var audio in files)
        {
            if (stillCurrent is not null && !stillCurrent())
            {
                break;
            }
            try
            {
                File.Delete(audio);
                deleted++;
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                // The next sweep tries again; a locked file is not a failure of
                // the session, but under "never keep audio" it is audio the user
                // believes is gone, so it is said.
                logger.RemoveFailed(Path.GetFileName(audio), e);
            }
        }
        return deleted;
    }
}
