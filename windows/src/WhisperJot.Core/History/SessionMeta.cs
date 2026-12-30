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
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Transcription;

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
    /// <summary>Delivery stopped. The transcript is available from History.</summary>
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
    /// <summary>The shape this build writes.</summary>
    public const int CurrentSchemaVersion = 1;

    /// <summary>
    /// The <see cref="ErrorCode"/> of a row that has its words, but perhaps not
    /// all of them: the model stopped before the end of the audio. The status
    /// still says where the text went.
    /// </summary>
    public const string PartialTranscriptCode = "partial";

    /// <summary>Whether words may be missing from the transcript.</summary>
    [JsonIgnore]
    public bool IsPartial => RawTranscript is not null && ErrorCode == PartialTranscriptCode;

    /// <summary>
    /// What the shape of this file is. Optional (like every field added after
    /// v1) so meta.json written by older builds still decodes, and read as
    /// <see cref="CurrentSchemaVersion"/> when absent.
    /// <para>
    /// It exists so a file this build cannot understand can be told apart from a
    /// file that is corrupt — and, above all, from a file that is ABSENT. Those
    /// three used to be one case: the reader returned null for all of them and
    /// every caller treated null as "this session does not exist".
    /// </para>
    /// </summary>
    public int? SchemaVersion { get; init; }

    internal static Guid CurrentRunId { get; } = Guid.NewGuid();

    /// <summary>The process that recorded this session. Absent in older files.</summary>
    [JsonPropertyName("runID")]
    public Guid? RunId { get; init; }

    /// <summary>New recordings need affirmative permission for crash recovery.</summary>
    public bool? RequiresRecoveryPermit { get; init; }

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

    /// <summary>A loss at the start, or a terminal capture fault, can leave no positive gap offset.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public bool CaptureInterrupted { get; init; }

    /// <summary>Unlike a model stopping early, missing input persists through a complete Retry.</summary>
    [JsonIgnore]
    public bool HasCaptureLoss => CaptureInterrupted || GapMarkers.Any(gap => gap > 0)
        || ErrorCode is "engine_died" or "disk_write" or "audio_gap";

    internal string? TranscriptCode(bool partial) => partial ? PartialTranscriptCode
        : ErrorCode is "engine_died" or "disk_write" ? ErrorCode
        : HasCaptureLoss ? "audio_gap" : null;

    /// <summary>What the service heard.</summary>
    public string? RawTranscript { get; init; }

    /// <summary>What was (or would have been) inserted.</summary>
    public string? CleanedTranscript { get; init; }

    /// <summary>A correction can restore the same words while a retry is in flight.</summary>
    [JsonPropertyName("correctionID")]
    public Guid? CorrectionId { get; init; }

    /// <summary>Stable failure code (see <see cref="Transcription.FailureMapping"/>).</summary>
    public string? ErrorCode { get; init; }

    /// <summary>Human-relevant error detail, such as the 404 body naming the model.</summary>
    public string? ErrorMessage { get; init; }

    /// <summary>The model that produced the text.</summary>
    [JsonPropertyName("modelID")]
    public string? ModelId { get; init; }

    /// <summary>
    /// The service this recording was made for (<see cref="TranscriptionProviderInfo.StableId"/>).
    /// A retry nobody asked for goes to that one only. Null in files written
    /// before it was recorded.
    /// </summary>
    public string? Provider { get; init; }

    /// <summary>For a broker, the selected model identifies who receives the recording.</summary>
    public string? RequestedModel { get; init; }

    /// <summary>Fingerprint of a configurable gateway or Azure resource, never the URL itself.</summary>
    [JsonPropertyName("endpointID")]
    public string? EndpointId { get; init; }

    /// <summary>Missing means background work may not send text to a second service.</summary>
    [JsonPropertyName("toneEndpointID")]
    public string? ToneEndpointId { get; init; }

    /// <summary>Earliest allowed retry, including fractional seconds.</summary>
    public DateTimeOffset? RetryNotBefore { get; init; }

    /// <summary>Bind the recording at capture or after a successful explicit retry.</summary>
    public SessionMeta Bind(TranscriptionSelection selection)
    {
        ArgumentNullException.ThrowIfNull(selection);
        return this with
        {
            Provider = selection.Provider.StableId(),
            RequestedModel = selection.RequestedModel,
            EndpointId = selection.EndpointId,
            ToneEndpointId = selection.ToneEndpointId,
        };
    }

    /// <summary>Legacy recordings have only the provider. New rows must match every saved destination.</summary>
    public bool MayGoTo(TranscriptionSelection selection)
    {
        ArgumentNullException.ThrowIfNull(selection);
        return MayGoTo(selection.Provider)
            && (RequestedModel is null || RequestedModel == selection.RequestedModel)
            && (EndpointId is null || EndpointId == selection.EndpointId);
    }

    /// <summary>Only a user-initiated retry can newly authorize sending text to Gemini.</summary>
    public TranscriptionSelection ForAutomaticRetry(TranscriptionSelection selection)
    {
        ArgumentNullException.ThrowIfNull(selection);
        return ToneEndpointId is not null && ToneEndpointId == selection.ToneEndpointId
            ? selection : selection.WithoutCleanup();
    }

    /// <summary>
    /// Whether a background retry may send this recording to <paramref name="current"/>.
    /// The audio was meant for one service: switching to another, or from one
    /// that runs on this PC, does not hand it the recordings still waiting.
    /// </summary>
    public bool MayGoTo(TranscriptionProvider current) =>
        Provider is null || string.Equals(Provider, current.StableId(), StringComparison.Ordinal);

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

/// <summary>
/// Why reading a meta.json came back empty. The distinction matters: a folder
/// with no meta at all but audio on disk still holds the user's words, and used
/// to be indistinguishable from a folder that was never a session.
/// </summary>
[System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1034:Nested types should not be visible",
    Justification = "A closed hierarchy (C#'s discriminated-union idiom, mirroring the Swift enum): MetaReadFailure.X reads as a case, and the cases' plain names would collide at namespace level.")]
public abstract record MetaReadFailure
{
    private MetaReadFailure()
    {
    }

    /// <summary>There is no meta.json in the folder.</summary>
    public sealed record Missing : MetaReadFailure;

    /// <summary>A meta.json is there and will not decode.</summary>
    /// <param name="Reason">What the decoder said, for the log.</param>
    public sealed record Corrupt(string Reason) : MetaReadFailure;

    /// <summary>
    /// A meta.json is there and could not be READ. Its bytes may be perfectly
    /// good, so nothing may replace it on the strength of this.
    /// </summary>
    /// <param name="Reason">What the file system said, for the log.</param>
    public sealed record Unreadable(string Reason) : MetaReadFailure;

    /// <summary>
    /// A meta.json that is well-formed JSON this build cannot map: a newer
    /// schema version, or a status a newer build added. A newer build reads it
    /// fine, so it is not this build's to replace either.
    /// </summary>
    /// <param name="Reason">What could not be mapped, for the log.</param>
    public sealed record Unrecognized(string Reason) : MetaReadFailure;

    /// <summary>
    /// Whether salvage may write over what is on disk. A file that is absent,
    /// or that nothing can decode, loses nothing by being replaced — but a file
    /// we merely failed to READ may hold the user's transcript, and replacing it
    /// on a transient error would destroy the very words salvage exists to save.
    /// </summary>
    public bool MayReplaceFile => this is not (Unreadable or Unrecognized);
}

/// <summary>Reads and writes meta.json atomically.</summary>
public static class SessionMetaFile
{
    /// <summary>
    /// The error code of a session the user discarded whose folder Windows would
    /// not delete at the time: not a dictation, and removed by the next reindex.
    /// </summary>
    public const string DiscardedCode = "discarded";

    /// <summary>
    /// Writes <paramref name="meta"/> into <paramref name="folder"/> through
    /// <see cref="AtomicFile"/>, so a crash leaves the old or the new file. Throws <see cref="IOException"/> or
    /// <see cref="UnauthorizedAccessException"/> when the disk refuses.
    /// </summary>
    public static void Write(SessionMeta meta, string folder)
    {
        ArgumentNullException.ThrowIfNull(meta);
        // Stamped on the way out rather than defaulted on the record, so a file
        // written before the field existed still reads back with no version —
        // which is how a pre-v1 file is told apart from one this build wrote.
        var stamped = meta.SchemaVersion is null
            ? meta with { SchemaVersion = SessionMeta.CurrentSchemaVersion }
            : meta;
        try
        {
            AtomicFile.Write(
                FileLayout.MetaJson(folder), JsonSerializer.SerializeToUtf8Bytes(stamped, CoreJsonContext.Default.SessionMeta));
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException
            && meta.Status == SessionStatus.Failed && (meta.RetryNotBefore.HasValue
                || meta.ErrorCode is "quota" or "manual_retry" or "account_action" or "retry_exhausted"))
        {
            // If the previous queued file survives a failed replacement, it
            // must not bypass a newly received restriction on the next launch.
            SetRecoveryPermit(folder, false);
            throw;
        }
    }

    /// <summary>The meta in <paramref name="folder"/>, or null if it is missing or unreadable.</summary>
    public static SessionMeta? TryRead(string folder) => Read(folder).Meta;

    // File.WriteAllBytes truncates an existing file in place (.NET 10 docs,
    // 2026-12-27), independent of the temporary file for meta.json.
    internal static void SetRecoveryPermit(string folder, bool permitted) =>
        File.WriteAllBytes(Path.Combine(folder, "auto-recover"), permitted ? new byte[] { 1 } : Array.Empty<byte>());

    internal static bool Permitted(string folder, bool required = true)
    {
        try
        {
            return File.ReadAllBytes(Path.Combine(folder, "auto-recover")) is [1];
        }
        catch (FileNotFoundException)
        {
            return !required;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            return false;
        }
    }

    /// <summary>
    /// <see cref="TryRead"/>, but saying what went wrong — and SAYING it: a
    /// decode failure used to be swallowed with no log at any level, so a
    /// session that had become invisible to History, crash recovery, retry and
    /// retention left no trace of having done so.
    /// </summary>
    /// <param name="folder">The session folder.</param>
    /// <returns>The meta, or why there is none.</returns>
    public static (SessionMeta? Meta, MetaReadFailure? Failure) Read(string folder)
    {
        byte[] bytes;
        try
        {
            bytes = File.ReadAllBytes(FileLayout.MetaJson(folder));
        }
        catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException)
        {
            return (null, new MetaReadFailure.Missing());
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // NOT absence. A sharing violation (a scanner or backup agent has
            // the file open), a permission, or a cloud-backed file that has not
            // hydrated all leave bytes on disk that may be the user's
            // transcript — and salvage replaces what it believes is absent.
            return (null, new MetaReadFailure.Unreadable(e.Message));
        }
        try
        {
            return JsonSerializer.Deserialize(bytes, CoreJsonContext.Default.SessionMeta) switch
            {
                null => (null, new MetaReadFailure.Corrupt("null")),
                // A newer file that still decodes is read as far as this
                // build's fields go, as the Swift reader does, so its session
                // stays visible.
                { RequiresRecoveryPermit: true, Status: SessionStatus.Recording or SessionStatus.Recorded
                    or SessionStatus.Transcribing } meta when !Permitted(folder) =>
                    (meta with { Status = SessionStatus.Cancelled, ErrorCode = "cancel_pending" }, null),
                { Status: SessionStatus.QueuedForRetry or SessionStatus.Failed } meta
                    when !Permitted(folder, meta.RequiresRecoveryPermit == true) =>
                    (meta with { Status = SessionStatus.Failed, ErrorCode = "manual_retry", ErrorMessage = null }, null),
                var meta => (meta, null),
            };
        }
        catch (JsonException e)
        {
            return (null, NewerShape(bytes) is { } newer ? newer : new MetaReadFailure.Corrupt(e.Message));
        }
    }

    /// <summary>
    /// Whether bytes that would not decode are a file from a newer build rather
    /// than damage: a JSON object with a schema version above this build's, or
    /// a status this build has no name for.
    /// </summary>
    private static MetaReadFailure.Unrecognized? NewerShape(byte[] bytes)
    {
        try
        {
            using var document = JsonDocument.Parse(bytes);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
            {
                return null;
            }
            if (root.TryGetProperty("schemaVersion", out var version) && version.TryGetInt32(out var number)
                && number > SessionMeta.CurrentSchemaVersion)
            {
                return new MetaReadFailure.Unrecognized($"schema version {number}");
            }
            if (root.TryGetProperty("status", out var status) && status.ValueKind == JsonValueKind.String
                && !SessionStatusIds.TryParse(status.GetString(), out _))
            {
                return new MetaReadFailure.Unrecognized("unknown status");
            }
            return null;
        }
        catch (JsonException)
        {
            return null;
        }
    }

    /// <summary>
    /// A minimal meta for a session folder whose own meta.json is gone or
    /// unreadable, so the audio inside it becomes a visible, retryable History
    /// row instead of a file nothing in the app can see.
    /// <para>
    /// The id is derived from the folder name rather than minted fresh: salvage
    /// runs on every reindex, and a random id would add a duplicate row each
    /// time if the repair write also failed. The start comes from the
    /// timestamp-prefixed folder name, falling back to the audio file's
    /// creation date.
    /// </para>
    /// </summary>
    /// <param name="folder">The session folder.</param>
    /// <param name="audioPath">The recording inside it.</param>
    /// <param name="time">The clock, for the last-resort start time.</param>
    public static SessionMeta Salvaged(string folder, string audioPath, TimeProvider time)
    {
        ArgumentNullException.ThrowIfNull(time);
        var name = Path.GetFileName(folder.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
        return new SessionMeta
        {
            SchemaVersion = SessionMeta.CurrentSchemaVersion,
            Id = DerivedId(name),
            StartedAt = StartDate(name) ?? CreationDate(audioPath) ?? time.GetUtcNow(),
            // Permanent until the user acts, and deliberately not a code the
            // automatic drain picks up: nothing is known about this recording, so
            // uploading it unasked is exactly the surprise crash recovery avoids
            // for older interruptions.
            Status = SessionStatus.Failed,
            ErrorCode = "meta_unreadable",
            ErrorMessage = "The details of this dictation were lost, but the audio is here — Retry to transcribe it.",
            AudioDurationSeconds = FileLayout.EstimatedDuration(audioPath)?.TotalSeconds,
        };
    }

    /// <summary>
    /// Stable id for a folder name, so repeated salvage of the same folder
    /// yields the same row. Same derivation as macOS, down to the bytes.
    /// </summary>
    internal static Guid DerivedId(string folderName)
    {
        var seed = Encoding.UTF8.GetBytes("jot-salvaged-session" + folderName);
        var bytes = SHA256.HashData(seed)[..16];
        // Presented as a v4-shaped UUID so nothing downstream has to care where
        // it came from.
        bytes[6] = (byte)((bytes[6] & 0x0F) | 0x40);
        bytes[8] = (byte)((bytes[8] & 0x3F) | 0x80);
        return new Guid(bytes, bigEndian: true);
    }

    /// <summary>Session folders are named <c>yyyyMMdd-HHmmss-XXXXXXXX</c>.</summary>
    internal static DateTimeOffset? StartDate(string folderName)
    {
        var parts = folderName.Split('-', StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length < 2)
        {
            return null;
        }
        return DateTime.TryParseExact(
            $"{parts[0]}-{parts[1]}", "yyyyMMdd-HHmmss", CultureInfo.InvariantCulture, DateTimeStyles.None, out var local)
            ? new DateTimeOffset(local, TimeZoneInfo.Local.GetUtcOffset(local))
            : null;
    }

    private static DateTimeOffset? CreationDate(string path)
    {
        var file = new FileInfo(path);
        return file.Exists ? new DateTimeOffset(file.CreationTimeUtc, TimeSpan.Zero) : null;
    }
}
