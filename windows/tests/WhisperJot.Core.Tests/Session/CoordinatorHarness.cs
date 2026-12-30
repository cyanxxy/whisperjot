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
using WhisperJot.Core.Audio;
using WhisperJot.Core.History;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Session;

/// <summary>
/// A single-threaded owner for the coordinator, standing in for the UI thread.
/// Nothing runs until the test pumps it, so every interleaving is deliberate.
/// </summary>
internal sealed class TestDispatcher : SynchronizationContext
{
    private readonly ConcurrentQueue<(SendOrPostCallback Callback, object? State)> _queue = new();

    // Pause publication before FIFO insertion, never move an enqueued callback.
    public bool HoldPublications { get; set; }
    private readonly Queue<(SendOrPostCallback Callback, object? State)> _paused = new();

    public override void Post(SendOrPostCallback d, object? state)
    {
        if (HoldPublications)
        {
            _paused.Enqueue((d, state));
            return;
        }
        _queue.Enqueue((d, state));
    }

    public int PublishPaused()
    {
        var count = _paused.Count;
        while (_paused.TryDequeue(out var item))
        {
            _queue.Enqueue(item);
        }
        return count;
    }

    public override void Send(SendOrPostCallback d, object? state) => Run(() => d(state));

    /// <summary>Runs <paramref name="action"/> as the owner, without draining queued work.</summary>
    public void Run(Action action)
    {
        var previous = Current;
        SetSynchronizationContext(this);
        try
        {
            action();
        }
        finally
        {
            SetSynchronizationContext(previous);
        }
    }

    /// <summary>Runs queued work until none is left. No time passes.</summary>
    public void Pump()
    {
        Run(() =>
        {
            for (var guard = 0; _queue.TryDequeue(out var item); guard++)
            {
                if (guard > 100_000)
                {
                    throw new InvalidOperationException("The dispatcher never went idle.");
                }
                item.Callback(item.State);
            }
        });
    }
}

internal sealed class FakeCapture(TimeProvider time) : IAudioCapture
{
    public event EventHandler<AudioLevelEventArgs>? LevelChanged;
    public event EventHandler<AudioCaptureMessageEventArgs>? DeviceChanged;
    public event EventHandler? WriteFailed;
    public event EventHandler<AudioCaptureMessageEventArgs>? EngineDied;

    public AudioCaptureException? StartError { get; set; }

    public AudioCaptureResult Result { get; set; } = new(16_000, TimeSpan.FromSeconds(1), []);

    /// <summary>Simulates the device drain so tests can act while a stop is in flight.</summary>
    public TimeSpan StopDelay { get; set; }

    public bool Started { get; private set; }

    public int StopCount { get; private set; }

    /// <summary>Simulates a slow device open (a Bluetooth headset).</summary>
    public TimeSpan StartDelay { get; set; }

    public async Task StartAsync(string pcmPath, Action<ReadOnlyMemory<byte>>? pcmSink = null, CancellationToken cancellationToken = default)
    {
        if (StartDelay > TimeSpan.Zero)
        {
            await Task.Delay(StartDelay, time, cancellationToken);
        }
        if (StartError is not null)
        {
            throw StartError;
        }
        Started = true;
    }

    /// <summary>Thrown by the stop, after its delay.</summary>
    public AudioCaptureException? StopError { get; set; }

    public async Task<AudioCaptureResult> StopAsync()
    {
        StopCount++;
        if (StopDelay > TimeSpan.Zero)
        {
            await Task.Delay(StopDelay, time);
        }
        if (StopError is not null)
        {
            throw StopError;
        }
        return Result;
    }

    public void RaiseLevel(float level) => LevelChanged?.Invoke(this, new AudioLevelEventArgs(level));

    public void RaiseDeviceChanged(string message) => DeviceChanged?.Invoke(this, new AudioCaptureMessageEventArgs(message));

    public void RaiseWriteFailed() => WriteFailed?.Invoke(this, EventArgs.Empty);

    public void RaiseEngineDied(string message) => EngineDied?.Invoke(this, new AudioCaptureMessageEventArgs(message));
}

internal sealed class FakeTranscription(TimeProvider time) : ITranscriptionService
{
    public TranscriptionResult Result { get; set; } = new("raw", "clean", "test");

    public TranscriptionException? Error { get; set; }

    /// <summary>Simulates a slow round-trip so tests can act mid-flight.</summary>
    public TimeSpan Delay { get; set; }

    public DictationContext? SeenContext { get; private set; }

    public int Calls { get; private set; }

    public async Task<TranscriptionResult> TranscribeAsync(
        string pcmPath, TimeSpan duration, DictationContext context, CancellationToken cancellationToken)
    {
        Calls++;
        SeenContext = context;
        if (Delay > TimeSpan.Zero)
        {
            await Task.Delay(Delay, time, cancellationToken);
        }
        return Error is null ? Result : throw Error;
    }
}

internal sealed class FakeInserter : ITextInserter
{
    public Action? During { get; set; }
    public InsertionOutcome Outcome { get; set; } = InsertionOutcome.Inserted;

    public string? InsertedText { get; private set; }

    public DictationContext? LastContext { get; private set; }

    public Task<InsertionOutcome> InsertAsync(string text, DictationContext context, CancellationToken cancellationToken)
    {
        InsertedText = text;
        LastContext = context;
        During?.Invoke();
        return Task.FromResult(Outcome);
    }
}

/// <summary>A coordinator wired to fakes, in a throwaway folder: tests never touch real recordings.</summary>
internal sealed class CoordinatorHarness : IDisposable
{
    private static readonly TimeSpan Step = TimeSpan.FromMilliseconds(20);

    public CoordinatorHarness(
        bool noiseHandling = false,
        string? beginRefusal = null,
        Func<DictationContext, CancellationToken, Task<IReadOnlyList<string>>>? screenTerms = null,
        bool rootIsAFile = false,
        ITranscriptionService? transcriptionOverride = null,
        Func<TranscriptionProvider>? currentProvider = null,
        Func<DictationContext, CancellationToken, Task<bool>>? secureFieldProbe = null,
        Func<TranscriptionSelection>? currentSelection = null)
    {
        Sandbox = Path.Combine(Path.GetTempPath(), $"whisperjot-tests-{Guid.NewGuid():N}");
        if (rootIsAFile)
        {
            // A regular file where the data folder should be: every folder create
            // under it fails, exactly as on a full or read-only volume.
            File.WriteAllBytes(Sandbox, []);
        }
        Capture = new FakeCapture(Time);
        Transcription = new FakeTranscription(Time);
        Coordinator = new DictationCoordinator(Dispatcher, new DictationCoordinatorDependencies(
            // Read at each key-down, so a test can hand the next session a fresh
            // engine while the previous one is still stopping.
            () => Capture, transcriptionOverride ?? Transcription, Inserter, new FileLayout(Sandbox))
        {
            Time = Time,
            CurrentProvider = currentProvider,
            CurrentSelection = currentSelection,
            NoiseHandlingEnabled = () => noiseHandling,
            BeginRefusal = () => beginRefusal,
            ScreenTerms = screenTerms,
            SecureFieldProbe = secureFieldProbe,
        });
        Coordinator.SessionUpdated += (_, e) => Updates.Add(e.Meta);
        Coordinator.SessionDiscarded += (_, e) => Discarded.Add(e.SessionId);
    }

    public TestDispatcher Dispatcher { get; } = new();

    public FakeTimeProvider Time { get; } = new(DateTimeOffset.Parse("2026-10-21T09:00:00Z", System.Globalization.CultureInfo.InvariantCulture));

    public string Sandbox { get; }

    public FakeCapture Capture { get; set; }

    public FakeTranscription Transcription { get; }

    public FakeInserter Inserter { get; } = new();

    public DictationCoordinator Coordinator { get; }

    public List<SessionMeta> Updates { get; } = [];

    public List<Guid> Discarded { get; } = [];

    public DictationState State => Coordinator.State;

    /// <summary>Sends an intent as the owner. Deferred work (the engine start) waits for <see cref="Pump"/>.</summary>
    public bool Handle(HotkeyIntent intent, int? press = null)
    {
        var accepted = false;
        Dispatcher.Run(() => accepted = Coordinator.Handle(intent, press));
        return accepted;
    }

    /// <summary>Runs deferred work; no time passes.</summary>
    public void Pump() => Dispatcher.Pump();

    /// <summary>A metered level from the engine's thread.</summary>
    public void Level(float level) => Capture.RaiseLevel(level);

    /// <summary>Lets time pass in small steps until <paramref name="condition"/> holds.</summary>
    public void WaitUntil(Func<bool> condition, TimeSpan? timeout = null)
    {
        var limit = timeout ?? TimeSpan.FromSeconds(10);
        Pump();
        for (var waited = TimeSpan.Zero; !condition() && waited < limit; waited += Step)
        {
            Time.Advance(Step);
            Pump();
        }
    }

    /// <summary>Lets time pass until the session reaches a terminal state.</summary>
    public void Settle() => WaitUntil(() => State.IsTerminal);

    /// <summary>Lets <paramref name="duration"/> pass.</summary>
    public void Elapse(TimeSpan duration)
    {
        var target = Time.GetUtcNow() + duration;
        Pump();
        while (Time.GetUtcNow() < target)
        {
            Time.Advance(Step);
            Pump();
        }
    }

    /// <summary>Runs an async owner method to completion, letting time pass as it needs.</summary>
    public void RunToCompletion(Func<Task> operation)
    {
        Task? task = null;
        Dispatcher.Run(() => task = operation());
        WaitUntil(() => task!.IsCompleted);
        Assert.True(task!.IsCompletedSuccessfully, $"operation did not complete: {task.Status}");
    }

    public static SessionMeta? ReadMeta(string folder) => SessionMetaFile.TryRead(folder);

    public void Dispose()
    {
        Coordinator.Dispose();
        if (Directory.Exists(Sandbox))
        {
            Directory.Delete(Sandbox, recursive: true);
        }
        else if (File.Exists(Sandbox))
        {
            File.Delete(Sandbox);
        }
    }
}
