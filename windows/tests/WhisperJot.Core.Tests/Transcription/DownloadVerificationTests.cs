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
using System.Net;
using System.Net.Http.Headers;
using System.Text;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Tests.Session;
using WhisperJot.Core.Transcription.Gguf;

namespace WhisperJot.Core.Tests.Transcription;

public sealed class DownloadVerificationTests
{
    private sealed class Progress : IProgress<double>
    {
        internal StringBuilder Values { get; } = new();

        public void Report(double value)
        {
            Assert.InRange(value, 0, 1);
            Assert.Equal(Math.Round(value * 4), value * 4);
            Values.Append((char)('0' + (int)(value * 4)));
        }
    }

    // RFC 9110 sections 14 and 15 and .NET 10 ContentRangeHeaderValue,
    // reviewed 2026-12-26. Every HTTP call terminates in this fixture.
    private sealed class Server(ModelSandbox box, string actions, CancellationTokenSource stop) : HttpMessageHandler
    {
        private readonly HttpRequestMessage _cdn = new(HttpMethod.Get, new Uri("https://cdn.invalid/piece"));
        internal StringBuilder Calls { get; } = new();

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var range = Assert.Single(request.Headers.Range!.Ranges);
            int start = (int)range.From!.Value;
            Assert.Equal(0, start % 1024);
            Assert.Equal(box.Bytes.Length - 1, range.To);
            bool original = request.RequestUri == box.Model.DownloadUri;
            Assert.True(original || request.RequestUri == _cdn.RequestUri);
            int index = Calls.Length / 2;
            Calls.Append(original ? 'O' : 'C').Append((char)('0' + start / 1024));
            if (index >= actions.Length) { throw new InvalidOperationException("unexpected request"); }
            char action = actions[index];
            if (action == 'C')
            {
                await stop.CancelAsync();
                cancellationToken.ThrowIfCancellationRequested();
            }
            byte[] data = action switch
            {
                'P' => box.Bytes[start..(start + 1024)],
                'R' => box.Bytes[start..],
                'F' => box.Bytes,
                'S' => box.Bytes[..1024],
                'W' or 'M' => [1],
                'O' => [.. box.Bytes, 1],
                'E' or 'Z' or 'N' => [],
                _ => throw new InvalidOperationException(actions),
            };
            var status = action switch
            {
                'F' or 'S' or 'E' => HttpStatusCode.OK,
                'N' => HttpStatusCode.ServiceUnavailable,
                _ => HttpStatusCode.PartialContent,
            };
            var response = new HttpResponseMessage(status) { RequestMessage = _cdn, Content = new ByteArrayContent(data) };
            if (status == HttpStatusCode.PartialContent && action != 'M')
            {
                // A zero or oversized body deliberately disagrees with the header.
                int offset = action == 'W' ? start + 1 : start;
                int end = Math.Min(box.Bytes.Length - 1, offset + Math.Max(1, data.Length) - 1);
                response.Content.Headers.ContentRange = new ContentRangeHeaderValue(offset, end, box.Bytes.Length);
            }
            return response;
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing) { _cdn.Dispose(); }
            base.Dispose(disposing);
        }
    }

    // TimeProvider.CreateTimer and FakeTimeProvider.Advance, .NET 10,
    // reviewed 2026-12-26. Disk work can outlast any fixed number of
    // scheduler yields. Resolve each one-shot retry as it is registered.
    private sealed class RetryClock : TimeProvider
    {
        public override ITimer CreateTimer(TimerCallback callback, object? state, TimeSpan dueTime, TimeSpan period)
        {
            Assert.Equal(Timeout.InfiniteTimeSpan, period);
            var clock = new FakeTimeProvider();
            var timer = clock.CreateTimer(callback, state, dueTime, period);
            if (dueTime != Timeout.InfiniteTimeSpan)
            {
                Assert.Equal(GgufDownloader.RetryPause, dueTime);
                clock.Advance(dueTime);
            }
            return timer;
        }
    }

    private static async Task<(string Calls, string Progress, bool Success)> RunAsync(
        ModelSandbox box, string script, CancellationToken token)
    {
        using var stop = CancellationTokenSource.CreateLinkedTokenSource(token);
        using var server = new Server(box, script, stop);
        using var client = new HttpClient(server);
        var downloader = new GgufDownloader(client, box.Root, "Test", new RetryClock()) { PieceTimeout = Timeout.InfiniteTimeSpan };
        var sink = new Progress();
        async Task<bool> TransferAsync(CancellationToken cancellationToken)
        {
            try
            {
                await downloader.InstallAsync(box.Model, sink, cancellationToken);
                return true;
            }
            catch (GgufInstallException)
            {
                return false;
            }
            catch (OperationCanceledException) when (script.Contains('C', StringComparison.Ordinal) && !token.IsCancellationRequested)
            {
                return false;
            }
        }
        bool success = await TransferAsync(stop.Token);
        return (server.Calls.ToString(), sink.Values.ToString(), success);
    }

    [Fact(Explicit = true)]
    public async Task Every_three_reply_prefix()
    {
        var token = TestContext.Current.CancellationToken;
        string path = Environment.GetEnvironmentVariable("JOT_DOWNLOAD_CASES")!;
        var rows = await File.ReadAllLinesAsync(path, token);
        Assert.Equal(864, rows.Length);
        using var box = new ModelSandbox();
        byte[] old = [9, 8, 7];
        foreach (var row in rows)
        {
            var f = row.Split(' ');
            int seed = int.Parse(f[0], CultureInfo.InvariantCulture);
            int count = int.Parse(f[4], CultureInfo.InvariantCulture);
            box.Write(box.Installed, old);
            box.Write(box.Partial, box.Bytes.AsSpan(0, seed * 1024));
            var (calls, progress, success) = await RunAsync(box, f[1], token);
            Assert.True(calls == f[2] && progress == f[3] && success == (count == 4),
                $"{row}: requests={calls}, progress={progress}, success={success}");
            Assert.Equal(success ? box.Bytes : old, await File.ReadAllBytesAsync(box.Installed, token));
            if (success)
            {
                Assert.False(File.Exists(box.Partial));
            }
            else
            {
                Assert.Equal(box.Bytes[..(count * 1024)], await File.ReadAllBytesAsync(box.Partial, token));
            }
        }
    }

    [Fact]
    public async Task Cancellation_then_resume_at_every_boundary()
    {
        var token = TestContext.Current.CancellationToken;
        for (int prefix = 0; prefix <= 3; prefix++)
        {
            using var box = new ModelSandbox();
            box.Write(box.Partial, []);
            var interrupted = await RunAsync(box, new string('P', prefix) + "C", token);
            Assert.False(interrupted.Success);
            Assert.False(File.Exists(box.Installed));
            Assert.Equal(box.Bytes[..(prefix * 1024)], await File.ReadAllBytesAsync(box.Partial, token));
            var resumed = await RunAsync(box, "R", token);
            Assert.True(resumed.Success);
            Assert.Equal($"O{prefix}", resumed.Calls);
            Assert.Equal(box.Bytes, await File.ReadAllBytesAsync(box.Installed, token));
            var cached = await RunAsync(box, "", token);
            Assert.True(cached.Success);
            Assert.Empty(cached.Calls);
        }
    }

    [Fact(Explicit = true)]
    public async Task Non_advancing_full_replies_exhaust_the_attempt_budget()
    {
        var violations = new List<string>();
        await CheckStallAsync("SSSSSS", violations, TestContext.Current.CancellationToken);
        await CheckStallAsync("EEEEEE", violations, TestContext.Current.CancellationToken);
        await CheckStallAsync("EPEPEP", violations, TestContext.Current.CancellationToken);
        Assert.True(violations.Count == 0, string.Join(" | ", violations));
    }

    private static async Task CheckStallAsync(string script, List<string> violations, CancellationToken token)
    {
        using var box = new ModelSandbox();
        int seed = script == "EEEEEE" ? 0 : 1024;
        box.Write(box.Partial, box.Bytes.AsSpan(0, seed));
        var result = await RunAsync(box, script + "NNN", token);
        Assert.False(result.Success);
        Assert.False(File.Exists(box.Installed));
        if (result.Calls.Length / 2 > GgufDownloader.Attempts)
        {
            violations.Add($"stall={script}, requests={result.Calls}, progress={result.Progress}");
        }
    }

    [Fact]
    public void Progress_is_scoped_to_the_current_attempt()
    {
        foreach (bool fail in new[] { false, true })
        {
            var owner = new TestDispatcher();
            var tracker = new ModelDownloads(owner);
            int changes = 0;
            tracker.Changed += (_, _) => changes++;
            IProgress<double>? late = null;
            owner.Run(() => Assert.True(tracker.Start("model", (progress, _) =>
            {
                late = progress;
                return fail ? Task.FromException(new IOException("fixture")) : Task.CompletedTask;
            })));
            Assert.Equal(fail, tracker.Failure("model") is IOException);
            var done = new TaskCompletionSource();
            owner.Run(() => Assert.True(tracker.Start("model", (progress, _) =>
            {
                progress.Report(0.25);
                return done.Task;
            })));
            owner.Run(() => Assert.False(tracker.Start("model", (_, _) => Task.CompletedTask)));
            owner.Pump();
            Assert.Equal(0.25, tracker.Progress("model"));
            Assert.Null(tracker.Failure("model"));
            int before = changes;
            late!.Report(0.875);
            owner.Pump();
            Assert.Equal(before, changes);
            Assert.Equal(0.25, tracker.Progress("model"));
            done.SetResult();
            owner.Pump();
            Assert.False(tracker.IsRunning("model"));
            Assert.Equal(0, tracker.Progress("model"));
        }
    }
}
