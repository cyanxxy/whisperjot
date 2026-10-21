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

using System.Text.Json;
using System.Text.Json.Serialization;
using WhisperJot.Core.Storage;

namespace WhisperJot.Core.History;

/// <summary>Where a session is in its life, as written to meta.json.</summary>
[JsonConverter(typeof(JsonStringEnumConverter<SessionStatus>))]
public enum SessionStatus
{
    /// <summary>Capturing.</summary>
    [JsonStringEnumMemberName("recording")] Recording,
    /// <summary>Audio finalized on disk; transcription not complete.</summary>
    [JsonStringEnumMemberName("recorded")] Recorded,
    /// <summary>Waiting for the service.</summary>
    [JsonStringEnumMemberName("transcribing")] Transcribing,
    /// <summary>Text landed at the cursor.</summary>
    [JsonStringEnumMemberName("inserted")] Inserted,
    /// <summary>Text left on the clipboard with a hint.</summary>
    [JsonStringEnumMemberName("copiedToClipboard")] CopiedToClipboard,
    /// <summary>Focus moved; the user was offered a chip.</summary>
    [JsonStringEnumMemberName("awaitingChip")] AwaitingChip,
    /// <summary>A secure field had focus; text in History only.</summary>
    [JsonStringEnumMemberName("heldSecure")] HeldSecure,
    /// <summary>Waiting in the retry queue.</summary>
    [JsonStringEnumMemberName("queuedForRetry")] QueuedForRetry,
    /// <summary>
    /// Transcribed after a crash or an offline drain. The text never went to
    /// the clipboard, so no UI may promise "ready to paste".
    /// </summary>
    [JsonStringEnumMemberName("recovered")] Recovered,
    /// <summary>No speech.</summary>
    [JsonStringEnumMemberName("silent")] Silent,
    /// <summary>Cancelled by the user.</summary>
    [JsonStringEnumMemberName("cancelled")] Cancelled,
    /// <summary>Ended with an error.</summary>
    [JsonStringEnumMemberName("failed")] Failed,
}

/// <summary>
/// A session's metadata: the source of truth for History. The JSON shape
/// matches the macOS app's meta.json (camelCase keys, ISO-8601 dates, absent
/// optionals omitted), pinned by shared/vectors/meta.
/// </summary>
public sealed record SessionMeta
{
    /// <summary>The session id.</summary>
    public required Guid Id { get; init; }

    /// <summary>When the hotkey went down.</summary>
    public required DateTimeOffset StartedAt { get; init; }

    /// <summary>Where the session is.</summary>
    public required SessionStatus Status { get; init; }

    /// <summary>The foreground executable at the start (see <see cref="Session.DictationContext"/>).</summary>
    public string? TargetProcessName { get; init; }

    /// <summary>A display name for the target app.</summary>
    public string? TargetAppName { get; init; }

    /// <summary>Audio length on disk, in seconds.</summary>
    public double? AudioDurationSeconds { get; init; }

    /// <summary>Seconds from the start where the audio may have a seam (device change).</summary>
    public IReadOnlyList<double> GapMarkers { get; init; } = [];

    /// <summary>What the service heard.</summary>
    public string? RawTranscript { get; init; }

    /// <summary>What was (or would have been) inserted.</summary>
    public string? CleanedTranscript { get; init; }

    /// <summary>Stable failure code (see <see cref="Transcription.FailureMapping"/>).</summary>
    public string? ErrorCode { get; init; }

    /// <summary>Human-relevant error detail, such as the 404 body naming the model.</summary>
    public string? ErrorMessage { get; init; }

    /// <summary>The model that produced the text.</summary>
    [JsonPropertyName("modelID")]
    public string? ModelId { get; init; }

    /// <summary>Key-up to terminal-state latency, in seconds.</summary>
    public double? PipelineSeconds { get; init; }

    /// <summary>
    /// How loud the room was (10th-percentile level, dBFS). Recorded on every
    /// session so noise thresholds can be calibrated from real dictations.
    /// </summary>
    [JsonPropertyName("noiseFloorDBFS")]
    public double? NoiseFloorDbfs { get; init; }

    /// <summary>How loud the speech got, in dBFS.</summary>
    [JsonPropertyName("speechPeakDBFS")]
    public double? SpeechPeakDbfs { get; init; }

    /// <summary>How many automatic retries have failed transiently.</summary>
    public int? RetryAttempts { get; init; }

    /// <summary>When the first automatic retry ran.</summary>
    public DateTimeOffset? FirstRetryAt { get; init; }

    /// <summary>When the latest automatic retry ran.</summary>
    public DateTimeOffset? LastRetryAt { get; init; }
}

/// <summary>Reads and writes meta.json atomically.</summary>
public static class SessionMetaFile
{
    /// <summary>
    /// Writes <paramref name="meta"/> into <paramref name="folder"/> via a temp
    /// file and a rename, so a crash leaves the old or the new file, never half
    /// of one. Throws <see cref="IOException"/> or
    /// <see cref="UnauthorizedAccessException"/> when the disk refuses.
    /// </summary>
    public static void Write(SessionMeta meta, string folder)
    {
        var destination = FileLayout.MetaJson(folder);
        var temp = destination + ".tmp";
        var bytes = JsonSerializer.SerializeToUtf8Bytes(meta, CoreJsonContext.Default.SessionMeta);
        File.WriteAllBytes(temp, bytes);
        File.Move(temp, destination, overwrite: true);
    }

    /// <summary>The meta in <paramref name="folder"/>, or null if it is missing or unreadable.</summary>
    public static SessionMeta? TryRead(string folder)
    {
        try
        {
            var bytes = File.ReadAllBytes(FileLayout.MetaJson(folder));
            return JsonSerializer.Deserialize(bytes, CoreJsonContext.Default.SessionMeta);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException)
        {
            return null;
        }
    }
}
