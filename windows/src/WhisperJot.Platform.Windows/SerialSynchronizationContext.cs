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

namespace WhisperJot.Platform.Windows;

/// <summary>
/// A single-threaded owner for the coordinator in hosts without a UI thread
/// (the headless harness): posted work runs one item at a time on the thread
/// that called <see cref="Run"/>, and awaits resume there. The WinUI app uses
/// its dispatcher's context instead.
/// </summary>
public sealed class SerialSynchronizationContext : SynchronizationContext, IDisposable
{
    private readonly BlockingCollection<(SendOrPostCallback Callback, object? State)> _queue = [];
    private int _ownerThreadId;

    /// <inheritdoc/>
    /// <remarks>
    /// Work posted after <see cref="Run"/> has finished (a late timer or network
    /// callback during exit) is dropped: there is no owner left to run it.
    /// </remarks>
    public override void Post(SendOrPostCallback d, object? state) => TryEnqueue(d, state);

    /// <inheritdoc/>
    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "The exception is captured and rethrown on the calling thread.")]
    public override void Send(SendOrPostCallback d, object? state)
    {
        if (Environment.CurrentManagedThreadId == _ownerThreadId)
        {
            d(state);
            return;
        }
        using var done = new ManualResetEventSlim();
        Exception? failure = null;
        var queued = TryEnqueue(_ =>
        {
            try
            {
                d(state);
            }
            catch (Exception e)
            {
                failure = e;
            }
            finally
            {
                done.Set();
            }
        }, null);
        if (!queued)
        {
            // Waiting would never end: nothing is left to run the callback.
            throw new InvalidOperationException("The owner thread has stopped.");
        }
        done.Wait();
        if (failure is not null)
        {
            throw new InvalidOperationException("A sent callback failed.", failure);
        }
    }

    /// <summary>Runs <paramref name="main"/> on the calling thread and pumps posted work until it completes.</summary>
    public void Run(Func<Task> main)
    {
        _ownerThreadId = Environment.CurrentManagedThreadId;
        var previous = Current;
        SetSynchronizationContext(this);
        try
        {
            var task = main();
            _ = task.ContinueWith(_ => _queue.CompleteAdding(), TaskScheduler.Default);
            foreach (var (callback, state) in _queue.GetConsumingEnumerable())
            {
                callback(state);
            }
            task.GetAwaiter().GetResult();
        }
        finally
        {
            SetSynchronizationContext(previous);
        }
    }

    /// <inheritdoc/>
    public void Dispose() => _queue.Dispose();

    private bool TryEnqueue(SendOrPostCallback d, object? state)
    {
        try
        {
            return _queue.TryAdd((d, state));
        }
        catch (Exception e) when (e is InvalidOperationException or ObjectDisposedException)
        {
            return false; // completed or disposed: the host is shutting down
        }
    }
}
