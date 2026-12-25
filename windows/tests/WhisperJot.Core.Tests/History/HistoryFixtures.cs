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

using System.Collections.Concurrent;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.History;
using WhisperJot.Core.Network;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;

namespace WhisperJot.Core.Tests.History;

/// <summary>A data folder in the temp directory, removed afterwards. Tests never touch the real one.</summary>
internal sealed class TempLayout : IDisposable
{
    public TempLayout()
    {
        Layout = new FileLayout(Path.Combine(Path.GetTempPath(), $"WhisperJotTests-{Guid.NewGuid():N}"));
        Directory.CreateDirectory(Layout.RecordingsRoot);
    }

    public FileLayout Layout { get; }

    public void Dispose()
    {
        Microsoft.Data.Sqlite.SqliteConnection.ClearAllPools();
        try
        {
            Directory.Delete(Layout.Root, recursive: true);
        }
        catch (IOException)
        {
        }
    }
}

/// <summary>A transcription service whose answer per session folder is scripted.</summary>
internal sealed class ScriptedTranscription : ITranscriptionService
{
    private readonly ConcurrentDictionary<string, Func<TranscriptionResult>> _answers = new(StringComparer.Ordinal);
    private readonly ConcurrentQueue<string> _calls = new();
    private Func<TranscriptionResult> _fallback = static () => new TranscriptionResult("hello", "Hello.", "stub");

    public int CallCount => _calls.Count;

    public DictationContext? SeenContext { get; private set; }

    public void Answer(string folder, Func<TranscriptionResult> answer) => _answers[Path.GetFileName(folder)] = answer;

    public void AnswerAll(Func<TranscriptionResult> answer)
    {
        _answers.Clear();
        _fallback = answer;
    }

    public Task<TranscriptionResult> TranscribeAsync(
        string pcmPath, TimeSpan duration, DictationContext context, CancellationToken cancellationToken)
    {
        var key = Path.GetFileName(Path.GetDirectoryName(pcmPath)) ?? "";
        _calls.Enqueue(key);
        SeenContext = context;
        var answer = _answers.TryGetValue(key, out var scripted) ? scripted : _fallback;
        return Task.FromResult(answer());
    }
}

/// <summary>A network whose status the test sets.</summary>
internal sealed class FakeNetwork(NetworkStatus status = NetworkStatus.Online) : INetworkReachability
{
    public NetworkStatus Status { get; private set; } = status;

    public event EventHandler<NetworkStatusChangedEventArgs>? StatusChanged;

    public void Set(NetworkStatus status)
    {
        Status = status;
        StatusChanged?.Invoke(this, new NetworkStatusChangedEventArgs(status));
    }
}

/// <summary>The shared setup of the History, retry and recovery suites.</summary>
public abstract class RetryFixture : IDisposable
{
    private readonly TempLayout _temp = new();

    protected RetryFixture()
    {
        Store = new HistoryStore(Layout);
        Clock = new FakeTimeProvider(new DateTimeOffset(2026, 10, 1, 17, 0, 0, TimeSpan.Zero));
    }

    internal FileLayout Layout => _temp.Layout;

    internal HistoryStore Store { get; }

    internal ScriptedTranscription Stub { get; } = new();

    internal FakeNetwork Network { get; } = new();

    internal FakeTimeProvider Clock { get; }

    internal int RetentionDays { get; set; } = 7;

    /// <summary>The service chosen now.</summary>
    internal TranscriptionProvider Chosen { get; set; } = TranscriptionProvider.Gemini;

    public void Dispose()
    {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing)
    {
        if (disposing)
        {
            _temp.Dispose();
        }
    }

    internal RetryQueue MakeQueue() => new(Store, Stub, Network, () => RetentionDays, () => Chosen, Clock);

    internal string MakeRow(
        SessionStatus status, string? code = null, string? transcript = null, bool audio = true, double ageSeconds = 600,
        TranscriptionProvider? madeFor = null)
    {
        var meta = new SessionMeta
        {
            Id = Guid.NewGuid(),
            StartedAt = Clock.GetUtcNow().AddSeconds(-ageSeconds),
            Status = status,
            ErrorCode = code,
            RawTranscript = transcript,
            CleanedTranscript = transcript,
            AudioDurationSeconds = 3,
            Provider = madeFor?.StableId(),
        };
        var folder = Path.Combine(Layout.RecordingsRoot, meta.Id.ToString("D"));
        Directory.CreateDirectory(folder);
        if (audio)
        {
            File.WriteAllBytes(FileLayout.AudioPcm(folder), new byte[8192]);
        }
        SessionMetaFile.Write(meta, folder);
        Store.Upsert(meta, folder);
        return folder;
    }

    internal static SessionMeta Meta(string folder) =>
        SessionMetaFile.TryRead(folder) ?? throw new InvalidOperationException($"No meta in {folder}");

    internal static DictationRecord Record(string folder) => DictationRecord.From(Meta(folder), folder);

    internal static Func<TranscriptionResult> Throws(Exception error) => () => throw error;
}
