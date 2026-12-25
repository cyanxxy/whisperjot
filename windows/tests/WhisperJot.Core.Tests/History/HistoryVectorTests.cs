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
using WhisperJot.Core.History;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.History;

/// <summary>Retry classification, retention and meta.json, replayed from the macOS-generated vectors.</summary>
public sealed class HistoryVectorTests
{
    private sealed record DispositionVector(IReadOnlyList<DispositionCase> Cases);

    public sealed record DispositionCase(ErrorSpec Error, bool Online, DispositionExpectation Expect)
    {
        public override string ToString() => $"{Error.Kind} (online: {Online})";
    }

    public sealed record ErrorSpec(string Kind, string? Detail, string? Model);

    public sealed record DispositionExpectation(string Disposition, string? Code, string? Message);

    private sealed record DrainTriggerVector(
        IReadOnlyList<string> Order, IReadOnlyList<TriggerRulesCase> Triggers, IReadOnlyList<DrainOrderCase> Drains);

    public sealed record TriggerRulesCase(string Name, IReadOnlyList<string> FailedCodes, bool MayLiftQuota)
    {
        public override string ToString() => Name;
    }

    public sealed record DrainOrderCase(IReadOnlyList<string> Pending, IReadOnlyList<string> Expect)
    {
        public override string ToString() => string.Join(" + ", Pending);
    }

    private sealed record RetentionVector(IReadOnlyList<RetentionCase> Cases);

    public sealed record RetentionCase(
        string Name, int AudioRetentionDays, double AgeSeconds, string Status, bool HasTranscript, bool IsPartial, bool SweepPurges, bool FinishPurges)
    {
        public override string ToString() => Name;
    }

    public static TheoryData<DispositionCase> DispositionCases() =>
        [.. SharedVectors.Load<DispositionVector>("retry-disposition.json").Cases];

    public static TheoryData<RetentionCase> RetentionCases() =>
        [.. SharedVectors.Load<RetentionVector>("retention.json").Cases];

    public static TheoryData<TriggerRulesCase> TriggerRulesCases() =>
        [.. SharedVectors.Load<DrainTriggerVector>("drain-triggers.json").Triggers];

    public static TheoryData<DrainOrderCase> DrainOrderCases() =>
        [.. SharedVectors.Load<DrainTriggerVector>("drain-triggers.json").Drains];

    [Theory]
    [MemberData(nameof(DispositionCases))]
    public void Retry_disposition_matches_the_macOS_classifier(DispositionCase vector)
    {
        Exception error = vector.Error.Kind switch
        {
            "audioUnreadable" => new InvalidDataException(vector.Error.Detail),
            "unexpected" => new InvalidOperationException(vector.Error.Detail),
            var kind => new TranscriptionException(
                Enum.Parse<TranscriptionErrorKind>(kind, ignoreCase: true), vector.Error.Detail, vector.Error.Model),
        };

        var (name, code, message) = RetryDisposition.Classify(error, vector.Online) switch
        {
            RetryDisposition.Offline => ("offline", null, null),
            RetryDisposition.Throttled => ("throttled", null, null),
            RetryDisposition.AccountWall wall => ("accountWall", wall.Code, null),
            RetryDisposition.ConfigWall config => ("configWall", null, config.Message),
            RetryDisposition.Transient transient => ("transient", transient.Code, null),
            RetryDisposition.Permanent permanent => ("permanent", permanent.Code, (string?)permanent.Message),
            var other => throw new InvalidOperationException($"Unexpected {other}"),
        };

        Assert.Equal(vector.Expect.Disposition, name);
        Assert.Equal(vector.Expect.Code, code);
        if (error is TranscriptionException)
        {
            Assert.Equal(vector.Expect.Message, message);
        }
    }

    [Fact]
    public void Every_error_kind_is_covered_by_the_vector()
    {
        var covered = SharedVectors.Load<DispositionVector>("retry-disposition.json").Cases
            .Select(c => c.Error.Kind).ToHashSet(StringComparer.OrdinalIgnoreCase);
        Assert.All(Enum.GetNames<TranscriptionErrorKind>(), kind => Assert.Contains(kind, covered));
    }

    [Theory]
    [MemberData(nameof(TriggerRulesCases))]
    public void Each_drain_trigger_re_sends_what_it_does_on_macOS(TriggerRulesCase vector)
    {
        var trigger = Enum.Parse<DrainTrigger>(vector.Name, ignoreCase: true);

        Assert.Equal(vector.FailedCodes, [.. trigger.FailedCodes().Order(StringComparer.Ordinal)]);
        Assert.Equal(vector.MayLiftQuota, trigger.MayLiftQuota());
    }

    [Theory]
    [MemberData(nameof(DrainOrderCases))]
    public void Queued_triggers_drain_in_the_macOS_order(DrainOrderCase vector)
    {
        var pending = vector.Pending.Aggregate(
            0, (mask, name) => mask | Enum.Parse<DrainTrigger>(name, ignoreCase: true).Bit());

        var drained = new List<string>();
        while (DrainTriggerRules.Next(pending) is { } next)
        {
            pending &= ~next.Bit();
            drained.Add(next.ToString());
        }

        Assert.Equal(vector.Expect, drained, StringComparer.OrdinalIgnoreCase);
    }

    /// <summary>
    /// The pending mask is indexed by the enum's values, so declaration order
    /// *is* drain order: a trigger inserted in the middle would silently
    /// reorder every drain.
    /// </summary>
    [Fact]
    public void The_trigger_declaration_order_matches_macOS()
    {
        var order = SharedVectors.Load<DrainTriggerVector>("drain-triggers.json").Order;

        Assert.Equal(order, Enum.GetNames<DrainTrigger>(), StringComparer.OrdinalIgnoreCase);
    }

    [Theory]
    [MemberData(nameof(RetentionCases))]
    public void Retention_matches_the_macOS_policy(RetentionCase vector)
    {
        Assert.Equal(vector.SweepPurges, Purges(vector, sweep: true));
        Assert.Equal(vector.FinishPurges, Purges(vector, sweep: false));
    }

    private static bool Purges(RetentionCase vector, bool sweep)
    {
        using var temp = new TempLayout();
        var now = new DateTimeOffset(2026, 9, 21, 14, 13, 20, TimeSpan.Zero);
        Assert.True(SessionStatusIds.TryParse(vector.Status, out var status));
        var meta = new SessionMeta
        {
            Id = Guid.NewGuid(),
            StartedAt = now.AddSeconds(-vector.AgeSeconds),
            Status = status,
            RawTranscript = vector.HasTranscript ? "words" : null,
            ErrorCode = vector.IsPartial ? SessionMeta.PartialTranscriptCode : null,
        };
        var folder = Path.Combine(temp.Layout.RecordingsRoot, "session");
        Directory.CreateDirectory(folder);
        SessionMetaFile.Write(meta, folder);
        var audio = FileLayout.AudioPcm(folder);
        File.WriteAllBytes(audio, new byte[8192]);

        if (sweep)
        {
            new RetentionPolicy(temp.Layout, new Microsoft.Extensions.Time.Testing.FakeTimeProvider(now)).PurgeExpiredAudio(vector.AudioRetentionDays);
        }
        else
        {
            RetentionPolicy.PurgeAudioIfNeverKeep(meta, folder, vector.AudioRetentionDays, Microsoft.Extensions.Logging.Abstractions.NullLogger.Instance);
        }
        return !File.Exists(audio);
    }

    [Fact]
    public void Retention_sweep_also_removes_derived_upload_copies()
    {
        using var temp = new TempLayout();
        var folder = Path.Combine(temp.Layout.RecordingsRoot, "session");
        Directory.CreateDirectory(folder);
        SessionMetaFile.Write(new SessionMeta { Id = Guid.NewGuid(), StartedAt = DateTimeOffset.UtcNow, Status = SessionStatus.Inserted, RawTranscript = "w" }, folder);
        File.WriteAllBytes(FileLayout.AudioPcm(folder), [1]);
        File.WriteAllBytes(Path.Combine(folder, "audio.wav"), [1]);

        Assert.Equal(2, new RetentionPolicy(temp.Layout).PurgeExpiredAudio(RetentionPolicy.NeverKeep));
        Assert.True(File.Exists(FileLayout.MetaJson(folder)));
    }

    // MARK: - meta.json written by the macOS app

    [Fact]
    public void A_full_macOS_meta_decodes_and_ignores_the_bundle_id()
    {
        var meta = LoadMeta("full.json");

        Assert.Equal(SessionMeta.CurrentSchemaVersion, meta.SchemaVersion);
        Assert.Equal(Guid.Parse("C2926C5A-3397-4C2B-9F3A-F2BE37FA225C"), meta.RunId);
        Assert.Equal(Guid.Parse("6F1A1E0C-6D1B-4B6E-9E0A-1B2C3D4E5F60"), meta.Id);
        Assert.Equal(new DateTimeOffset(2026, 9, 21, 14, 13, 20, TimeSpan.Zero), meta.StartedAt);
        Assert.Equal(SessionStatus.Inserted, meta.Status);
        Assert.Null(meta.TargetProcessName);
        Assert.Equal("Slack", meta.TargetAppName);
        Assert.Equal(4.25, meta.AudioDurationSeconds);
        Assert.Equal([1.5], meta.GapMarkers);
        Assert.Equal("um so let's meet at 2 actually 3", meta.RawTranscript);
        Assert.Equal("Let's meet at 3.", meta.CleanedTranscript);
        Assert.Equal("gemini-transcribe-1/smart", meta.ModelId);
        Assert.Equal(0.75, meta.PipelineSeconds);
        Assert.Equal(-52.5, meta.NoiseFloorDbfs);
        Assert.Equal(-18, meta.SpeechPeakDbfs);
        Assert.Equal(2, meta.RetryAttempts);
        Assert.Equal(meta.StartedAt.AddSeconds(60), meta.FirstRetryAt);
        Assert.Equal(meta.StartedAt.AddSeconds(120), meta.LastRetryAt);
    }

    [Fact]
    public void A_minimal_macOS_meta_decodes_with_absent_optionals()
    {
        var meta = LoadMeta("legacy-minimal.json");
        Assert.Equal(SessionStatus.QueuedForRetry, meta.Status);
        Assert.Empty(meta.GapMarkers);
        Assert.Null(meta.RetryAttempts);
        Assert.Null(meta.AudioDurationSeconds);
    }

    [Fact]
    public void A_failed_macOS_meta_keeps_its_error()
    {
        var meta = LoadMeta("failed.json");
        Assert.Equal(SessionStatus.Failed, meta.Status);
        Assert.Equal("model", meta.ErrorCode);
        Assert.Equal("model gemini-x not accessible", meta.ErrorMessage);
    }

    [Fact]
    public void Meta_round_trips_through_disk()
    {
        using var temp = new TempLayout();
        var folder = Path.Combine(temp.Layout.RecordingsRoot, "s");
        Directory.CreateDirectory(folder);
        var meta = LoadMeta("full.json") with { TargetProcessName = "slack" };

        SessionMetaFile.Write(meta, folder);
        var read = SessionMetaFile.TryRead(folder);

        Assert.NotNull(read);
        Assert.Equal(meta with { GapMarkers = read.GapMarkers }, read);
        Assert.Equal(meta.GapMarkers, read.GapMarkers);
        Assert.False(File.Exists(FileLayout.MetaJson(folder) + ".tmp"));
    }

    // MARK: - Crash recovery: the triage, the labels, the budget

    private sealed record RecoveryVector(
        int MaxAttempts,
        double RetryWindowSeconds,
        string RecoveredCode,
        string NoAudioCode,
        IReadOnlyList<TriageCase> Triage,
        IReadOnlyList<LabelCase> Labels,
        IReadOnlyList<QuotaDayCase> QuotaDay);

    public sealed record TriageCase(bool HasTranscript, bool HasAudio, bool IsMostRecent, string Disposition);

    public sealed record LabelCase(string? PreviousCode, string? ExistingMessage, string Code, string? Message);

    public sealed record QuotaDayCase(string Since, string Now, bool IsNewDay);

    /// <summary>
    /// The crash-recovery contract, which had no vector at all — both platforms
    /// implemented it from prose, and had already drifted.
    /// </summary>
    [Fact]
    public void Recovery_triage_labels_and_budget_match_macOS()
    {
        var v = SharedVectors.Load<RecoveryVector>("recovery.json");

        Assert.Equal(RetryQueue.MaxAttempts, v.MaxAttempts);
        Assert.Equal(RetryQueue.RetryWindow.TotalSeconds, v.RetryWindowSeconds);
        Assert.Equal(RecoveryTriage.RecoveredCode, v.RecoveredCode);
        Assert.Equal(RecoveryTriage.NoAudioCode, v.NoAudioCode);

        Assert.All(v.Triage, c => Assert.Equal(
            Enum.Parse<RecoveryDisposition>(c.Disposition, ignoreCase: true),
            RecoveryTriage.Decide(c.HasTranscript, c.HasAudio, c.IsMostRecent)));

        Assert.All(v.Labels, c => Assert.Equal(
            (c.Code, c.Message), RecoveryTriage.ManualRetryLabels(c.PreviousCode, c.ExistingMessage)));

        // Pacific, because the quota resets on Google's clock — including the two
        // cases either side of midnight there.
        Assert.All(v.QuotaDay, c => Assert.Equal(
            c.IsNewDay,
            RetryQueue.IsNewQuotaDay(DateTimeOffset.Parse(c.Since, CultureInfo.InvariantCulture), DateTimeOffset.Parse(c.Now, CultureInfo.InvariantCulture))));
    }

    /// <summary>
    /// A hand-authored meta.json from before <c>schemaVersion</c> existed. A build
    /// that cannot read it would make every dictation recorded by an older build
    /// vanish from History at once.
    /// </summary>
    [Fact]
    public void Meta_from_before_the_schema_version_still_decodes()
    {
        var meta = LoadMeta("pre-schema-version.json");

        Assert.Null(meta.SchemaVersion); // absent means v1, not unreadable
        Assert.Equal(SessionStatus.Inserted, meta.Status);
        Assert.Equal("written before schemaVersion existed", meta.CleanedTranscript);
    }

    private static SessionMeta LoadMeta(string name)
    {
        using var temp = new TempLayout();
        var folder = Path.Combine(temp.Layout.RecordingsRoot, "s");
        Directory.CreateDirectory(folder);
        File.Copy(Path.Combine(AppContext.BaseDirectory, "vectors", "meta", name), FileLayout.MetaJson(folder));
        return SessionMetaFile.TryRead(folder) ?? throw new InvalidDataException($"{name} did not decode");
    }
}
