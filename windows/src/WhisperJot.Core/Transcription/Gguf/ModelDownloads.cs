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

using System.Diagnostics.CodeAnalysis;

namespace WhisperJot.Core.Transcription.Gguf;

/// <summary>A download started, moved on, or ended.</summary>
/// <param name="id">The model's id.</param>
public sealed class ModelDownloadChangedEventArgs(string id) : EventArgs
{
    /// <summary>The model's id.</summary>
    public string Id { get; } = id;
}

/// <summary>
/// The model downloads the user started, held outside the window that started
/// them (macOS <c>ModelDownloads</c>). Kept by the window, closing it stopped a
/// download of a gigabyte without a word, and the window came back offering to
/// start it again.
/// </summary>
/// <remarks>
/// Single-owner: every member is called on the <see cref="SynchronizationContext"/>
/// it was made with, the UI thread in the app. Progress reported from other
/// threads is posted to it, and <see cref="Changed"/> is raised on it. Nothing locks.
/// </remarks>
/// <param name="owner">The context every call and every event is on.</param>
public sealed class ModelDownloads(SynchronizationContext owner)
{
    private readonly SynchronizationContext _owner = owner ?? throw new ArgumentNullException(nameof(owner));
    private readonly Dictionary<string, Running> _running = new(StringComparer.Ordinal);
    private readonly Dictionary<string, Exception> _failures = new(StringComparer.Ordinal);

    /// <summary>A download started, reported progress, or ended.</summary>
    public event EventHandler<ModelDownloadChangedEventArgs>? Changed;

    /// <summary>Whether <paramref name="id"/> is downloading.</summary>
    public bool IsRunning(string id) => _running.ContainsKey(id);

    /// <summary>From 0 to 1 while <paramref name="id"/> downloads; 0 otherwise.</summary>
    public double Progress(string id) => _running.TryGetValue(id, out var run) ? run.Fraction : 0;

    /// <summary>Why the last download of <paramref name="id"/> stopped, until the next one starts; null if it finished.</summary>
    public Exception? Failure(string id) => _failures.GetValueOrDefault(id);

    /// <summary>Runs <paramref name="download"/> unless <paramref name="id"/> is already downloading.</summary>
    /// <param name="id">The model's id.</param>
    /// <param name="download">The download, given where to report progress (from any thread) and what stops it.</param>
    /// <returns>False when one was already running, and nothing was started.</returns>
    public bool Start(string id, Func<IProgress<double>, CancellationToken, Task> download)
    {
        ArgumentNullException.ThrowIfNull(download);
        if (_running.ContainsKey(id))
        {
            return false;
        }
        var run = new Running();
        _running[id] = run;
        _failures.Remove(id);
        Changed?.Invoke(this, new ModelDownloadChangedEventArgs(id));
        _ = RunAsync(id, run, download);
        return true;
    }

    /// <summary>Stops the download of <paramref name="id"/>, if there is one.</summary>
    public void Cancel(string id)
    {
        if (_running.TryGetValue(id, out var run))
        {
            run.Stop.Cancel();
        }
    }

    /// <summary>Stops every download, for quitting.</summary>
    public void CancelAll()
    {
        foreach (var run in _running.Values)
        {
            run.Stop.Cancel();
        }
    }

    [SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "A fault boundary: whatever a download throws becomes its failure, never an unobserved task.")]
    private async Task RunAsync(string id, Running run, Func<IProgress<double>, CancellationToken, Task> download)
    {
        Exception? failure = null;
        try
        {
            // No ConfigureAwait(false): what follows belongs to the owner.
            await download(new Reporter(this, id, run), run.Stop.Token);
        }
        catch (Exception e)
        {
            failure = e;
        }
        _running.Remove(id);
        run.Stop.Dispose();
        if (failure is not null)
        {
            _failures[id] = failure;
        }
        Changed?.Invoke(this, new ModelDownloadChangedEventArgs(id));
    }

    /// <summary>A report that lands after its download ended must not bring the bar back.</summary>
    private void Reported(string id, Running run, double fraction)
    {
        if (_running.TryGetValue(id, out var current) && ReferenceEquals(current, run))
        {
            run.Fraction = fraction;
            Changed?.Invoke(this, new ModelDownloadChangedEventArgs(id));
        }
    }

    private sealed class Running
    {
        public CancellationTokenSource Stop { get; } = new();

        public double Fraction { get; set; }
    }

    private sealed class Reporter(ModelDownloads downloads, string id, Running run) : IProgress<double>
    {
        public void Report(double value) => downloads._owner.Post(_ => downloads.Reported(id, run, value), null);
    }
}
