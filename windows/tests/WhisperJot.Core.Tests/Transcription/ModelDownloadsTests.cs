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

using WhisperJot.Core.Tests.Session;
using WhisperJot.Core.Transcription.Gguf;

namespace WhisperJot.Core.Tests.Transcription;

/// <summary>
/// The tracker exists for what a window's own state got wrong: a second click
/// while a download runs, and progress that outlives the download.
/// </summary>
public sealed class ModelDownloadsTests
{
    private readonly TestDispatcher _ui = new();
    private readonly ModelDownloads _downloads;

    public ModelDownloadsTests() => _downloads = new ModelDownloads(_ui);

    private bool Start(string id, Func<IProgress<double>, CancellationToken, Task> download)
    {
        var started = false;
        _ui.Run(() => started = _downloads.Start(id, download));
        return started;
    }

    [Fact]
    public void A_second_start_while_one_runs_downloads_once()
    {
        var gate = new TaskCompletionSource();
        var starts = 0;
        Task Download(IProgress<double> progress, CancellationToken stop)
        {
            starts++;
            return gate.Task;
        }

        Assert.True(Start("parakeet", Download));
        Assert.False(Start("parakeet", Download));
        Assert.True(_downloads.IsRunning("parakeet"));
        Assert.False(_downloads.IsRunning("whisper"));

        gate.SetResult();
        _ui.Pump();
        Assert.Equal(1, starts);
        Assert.False(_downloads.IsRunning("parakeet"));
        Assert.Null(_downloads.Failure("parakeet"));
    }

    [Fact]
    public void Progress_reaches_the_owner_and_a_late_report_does_not_bring_it_back()
    {
        var gate = new TaskCompletionSource();
        IProgress<double>? reporter = null;
        var changes = 0;
        _downloads.Changed += (_, e) => changes += e.Id == "whisper" ? 1 : 0;
        Start("whisper", (progress, _) =>
        {
            reporter = progress;
            return gate.Task;
        });

        reporter!.Report(0.4);
        Assert.Equal(0, _downloads.Progress("whisper")); // not until the owner runs it
        _ui.Pump();
        Assert.Equal(0.4, _downloads.Progress("whisper"));

        gate.SetResult();
        _ui.Pump();
        var settled = changes;
        // The downloader's own thread can still be holding a report.
        reporter.Report(0.9);
        _ui.Pump();
        Assert.Equal(0, _downloads.Progress("whisper"));
        Assert.False(_downloads.IsRunning("whisper"));
        Assert.Equal(settled, changes);
    }

    [Fact]
    public void Cancelling_stops_that_download_and_says_why_until_the_next_try()
    {
        Start("parakeet", (_, stop) => Task.Delay(Timeout.Infinite, stop));
        Start("whisper", (_, stop) => Task.Delay(Timeout.Infinite, stop));

        _ui.Run(() => _downloads.Cancel("parakeet"));
        _ui.Pump();
        Assert.IsAssignableFrom<OperationCanceledException>(_downloads.Failure("parakeet"));
        Assert.False(_downloads.IsRunning("parakeet"));
        Assert.True(_downloads.IsRunning("whisper"));

        Assert.True(Start("parakeet", (_, _) => Task.CompletedTask));
        Assert.Null(_downloads.Failure("parakeet"));

        _ui.Run(_downloads.CancelAll);
        _ui.Pump();
        Assert.False(_downloads.IsRunning("whisper"));
    }

    [Fact]
    public void A_download_that_throws_becomes_its_failure()
    {
        Start("whisper", (_, _) => throw new GgufInstallException("No room on the disk."));

        Assert.False(_downloads.IsRunning("whisper"));
        Assert.Equal("No room on the disk.", _downloads.Failure("whisper")?.Message);
    }
}
