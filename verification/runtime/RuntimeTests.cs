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

using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Transcription;
using WhisperJot.Core.Transcription.Gguf;
using WhisperJot.Platform.Windows;
using Device = WhisperJot.Platform.Windows.GgufTranscribeNative;

public sealed class RuntimeTests
{
    private static readonly GgufModel A = LocalModels.BuiltIn[0], B = LocalModels.BuiltIn[1];
    private static readonly float[] Input = Enumerable.Repeat(0.25f, 24_000).ToArray();

    private sealed class Fixture : IDisposable
    {
        internal readonly DirectoryInfo Directory = System.IO.Directory.CreateTempSubdirectory("jot-runtime-");
        internal readonly FakeTimeProvider Clock = new();
        internal readonly FileLayoutRoot Root;
        internal readonly GgufRuntime Runtime;
        internal GgufDevice Preference = GgufDevice.Auto;
        internal TimeSpan Idle = TimeSpan.FromMinutes(5);

        internal Fixture()
        {
            Root = new FileLayoutRoot(Directory.FullName);
            Device.Reset(new GpuGuard(Root, "1").MarkerPath);
            Runtime = new GgufRuntime(Root, "1", () => Preference, () => Idle, () => true,
                Clock, NullLogger<GgufRuntime>.Instance);
        }

        internal Task<ClipRun> DecodeAsync(GgufModel model, CancellationToken token, string? language = null) =>
            Runtime.TranscribeAsync(model, Input, [], language, TimeSpan.FromMinutes(1), token);

        public void Dispose()
        {
            Runtime.Dispose();
            Assert.Empty(Device.Sessions);
            Directory.Delete(true);
        }
    }

    [Fact]
    public async Task Only_result_bearing_statuses_may_read_the_current_words()
    {
        var token = TestContext.Current.CancellationToken;
        using var f = new Fixture { Preference = GgufDevice.Cpu };
        foreach (var status in Enumerable.Range(0, 22))
        foreach (bool empty in new[] { false, true })
        {
            Device.Script.Enqueue((Device.Ok, "previous words"));
            Assert.Equal("previous words", (await f.DecodeAsync(A, token)).Text);
            Device.Script.Enqueue((status, empty ? "  " : " current "));
            int before = Device.Reads;
            bool partial = status is 13 or 18 or 19;
            if (status is 0 or 21 || (partial && !empty))
            {
                var clip = await f.DecodeAsync(A, token);
                Assert.Equal(status == 21 || empty ? "" : "current", clip.Text);
                Assert.Equal(partial, clip.StoppedEarly);
            }
            else
            {
                var error = await Assert.ThrowsAsync<TranscriptionException>(() => f.DecodeAsync(A, token));
                Assert.Equal(TranscriptionErrorKind.LocalModel, error.Kind);
            }
            Assert.Equal(status == 0 || partial ? 1 : 0, Device.Reads - before);
        }
        Assert.Single(Device.Opens);
        Assert.Equal(Device.BackendMaskCpu, Device.Allowed);
    }

    [Fact]
    public async Task Startup_device_policy_and_model_switches()
    {
        var token = TestContext.Current.CancellationToken;
        var flags = new[] { false, true };
        foreach (var pref in Enum.GetValues<GgufDevice>())
        foreach (var marker in new[] { "", "1", "2" })
        foreach (bool available in flags)
        foreach (bool rejected in flags)
        foreach (bool failedBefore in flags)
        {
            using var f = new Fixture { Preference = pref };
            if (marker.Length != 0) { await File.WriteAllTextAsync(Device.Marker!, marker, token); }
            Device.Available = available;
            Device.RejectGpuLoad = rejected;
            if (failedBefore) { new GpuHealth(f.Root, "1").RememberFailure("display (vulkan, 1)", "fixture"); }
            bool allowed = pref != GgufDevice.Cpu && marker != "1";
            bool tryGpu = allowed && available && (pref == GgufDevice.Gpu || !failedBefore);
            await f.Runtime.PrewarmAsync(A, () => false, token);
            Assert.Empty(Device.Opens);
            await f.Runtime.PrewarmAsync(A, () => true, token);
            Assert.Equal(allowed ? Device.BackendMaskAll : Device.BackendMaskCpu, Device.Allowed);
            Assert.Equal(tryGpu, Device.Opens[0].Gpu);
            Assert.Equal(tryGpu && !rejected, Device.Opens[^1].Gpu);
            int count = Device.Opens.Count;
            await f.Runtime.PrewarmAsync(A, () => true, token);
            Assert.Equal(count, Device.Opens.Count);
            await f.Runtime.UnloadAsync(B, token);
            Assert.Equal(A.DisplayName, f.Runtime.Status.Model);
            await f.Runtime.PrewarmAsync(B, () => true, token);
            Assert.Single(Device.Sessions);
            Assert.Equal(B.DisplayName, f.Runtime.Status.Model);
            await f.Runtime.UnloadAsync(B, token);
            Assert.Empty(Device.Sessions);
            Assert.Null(f.Runtime.Status.Model);
        }
    }

    [Fact]
    public async Task Backend_and_memory_failures_have_different_scopes()
    {
        var token = TestContext.Current.CancellationToken;
        foreach (int failure in new[] { Device.ErrBackend, Device.ErrOutOfMemory })
        foreach (bool hint in new[] { true, false })
        foreach (bool cpuSucceeds in new[] { true, false })
        {
            using var f = new Fixture();
            if (hint) { Device.Script.Enqueue((Device.ErrUnsupportedLanguage, "")); }
            Device.Script.Enqueue((failure, ""));
            Device.Script.Enqueue((cpuSucceeds ? Device.Ok : 1, "recovered"));
            if (cpuSucceeds)
            {
                var clip = await f.DecodeAsync(A, token, hint ? "en" : null);
                Assert.Equal("recovered", clip.Text);
            }
            else
            {
                await Assert.ThrowsAsync<TranscriptionException>(() => f.DecodeAsync(A, token, hint ? "en" : null));
            }
            Assert.Equal(hint ? 3 : 2, Device.Runs.Count);
            Assert.Equal(hint ? "en" : null, Device.Runs[0].Language);
            Assert.Equal((true, (string?)null), Device.Runs[^2]);
            Assert.Equal((false, (string?)null), Device.Runs[^1]);
            var health = new GpuHealth(f.Root, "1");
            Assert.Equal(failure == Device.ErrBackend && cpuSucceeds, health.Failure("display (vulkan, 1)", A.Id) != null);
            await f.Runtime.PrewarmAsync(B, () => true, token);
            Assert.Equal(failure == Device.ErrOutOfMemory, Device.Opens[^1].Gpu);
            await f.Runtime.RetryGpuAsync(token);
            Assert.Empty(Device.Sessions);
            Assert.Null(health.Failure("display (vulkan, 1)", A.Id));
            await f.Runtime.PrewarmAsync(A, () => true, token);
            Assert.True(Device.Opens[^1].Gpu);
        }
    }

    [Fact]
    public async Task Integrated_device_comparison_preserves_exactly_one_session()
    {
        var token = TestContext.Current.CancellationToken;
        foreach (var pref in new[] { GgufDevice.Auto, GgufDevice.Gpu })
        foreach (int gpu in new[] { 299, 300, 301 })
        foreach (int cpu in new[] { 0, 299, 300, 301, 302 })
        {
            using var f = new Fixture { Preference = pref };
            Device.Integrated = true;
            Device.GpuTime = TimeSpan.FromMilliseconds(gpu);
            Device.CpuTime = cpu == 0 ? null : TimeSpan.FromMilliseconds(cpu);
            await f.Runtime.PrewarmAsync(A, () => true, token);
            bool compare = gpu > 300 && pref == GgufDevice.Auto;
            bool chooseCpu = compare && cpu != 0 && cpu < gpu;
            Assert.Equal(compare ? 2 : 1, Device.Opens.Count);
            Assert.Equal(chooseCpu, Assert.Single(Device.Sessions).Value == IntPtr.Zero);
            Assert.Equal(chooseCpu, new GpuHealth(f.Root, "1").Failure("display (vulkan, 1)", A.Id)?.Slow == true);
        }
    }

    [Fact]
    public async Task Busy_transcription_rearms_idle_unload_and_cancellation_does_not_free_a_live_session()
    {
        var token = TestContext.Current.CancellationToken;
        using var f = new Fixture();
        await f.Runtime.PrewarmAsync(A, () => true, token);
        f.Clock.Advance(f.Idle - TimeSpan.FromTicks(1));
        Assert.Single(Device.Sessions);
        using var cancelled = CancellationTokenSource.CreateLinkedTokenSource(token);
        cancelled.Cancel();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => f.DecodeAsync(B, cancelled.Token));
        Assert.Empty(Device.Runs);
        Device.DuringRun = () =>
        {
            f.Clock.Advance(TimeSpan.FromTicks(1));
            Assert.Single(Device.Sessions);
        };
        Device.Script.Enqueue((Device.Ok, "words"));
        Assert.Equal("words", (await f.DecodeAsync(A, token)).Text);
        f.Clock.Advance(f.Idle - TimeSpan.FromTicks(1));
        Assert.Single(Device.Sessions);
        f.Clock.Advance(TimeSpan.FromTicks(1));
        Assert.Empty(Device.Sessions);
        f.Idle = TimeSpan.Zero;
        await f.Runtime.PrewarmAsync(A, () => true, token);
        f.Clock.Advance(TimeSpan.FromDays(1));
        Assert.Single(Device.Sessions);
    }

    [Fact]
    public async Task Cancellation_and_competing_work_wait_for_the_active_piece()
    {
        var token = TestContext.Current.CancellationToken;
        var model = A with { Architecture = "sensevoice" };
        var samples = Enumerable.Repeat(0.25f, 600_000).ToArray();
        foreach (bool cancel in new[] { false, true })
        foreach (var operation in new[] { "switch", "stale", "unload", "other" })
        {
            using var f = new Fixture();
            using var stop = CancellationTokenSource.CreateLinkedTokenSource(token);
            Task? pending = null;
            bool wanted = true;
            Device.DuringRun = () =>
            {
                if (pending != null) { return; }
                pending = operation switch
                {
                    "switch" or "stale" => f.Runtime.PrewarmAsync(B, () => wanted, token),
                    "unload" => f.Runtime.UnloadAsync(model, token),
                    _ => f.Runtime.UnloadAsync(B, token),
                };
                Assert.False(pending.IsCompleted);
                wanted = operation != "stale";
                if (cancel) { stop.Cancel(); }
            };
            Device.Script.Enqueue((Device.Ok, "first"));
            Device.Script.Enqueue((Device.Ok, "second"));
            var task = f.Runtime.TranscribeAsync(model, samples, [], null, TimeSpan.FromMinutes(1), stop.Token);
            if (cancel) { await Assert.ThrowsAnyAsync<OperationCanceledException>(() => task); }
            else { Assert.Equal("first second", (await task).Text); }
            await pending!.WaitAsync(token);
            Assert.Equal(cancel ? 1 : 2, Device.Runs.Count);
            Assert.Equal(operation == "switch" ? 2 : 1, Device.Opens.Count);
            Assert.Equal(operation == "unload" ? null : operation == "switch" ? B.DisplayName : model.DisplayName,
                         f.Runtime.Status.Model);
        }
    }

    [Fact]
    public async Task Detector_does_not_consume_the_only_idle_timer()
    {
        var token = TestContext.Current.CancellationToken;
        var failures = new List<string>();
        foreach (bool overlap in new[] { false, true })
        foreach (var pref in Enum.GetValues<GgufDevice>())
        {
            using var f = new Fixture { Preference = pref };
            var detector = LocalModels.SpeechDetector;
            Directory.CreateDirectory(GgufCatalog.Directory(f.Root));
            using (var file = File.Create(GgufCatalog.FilePath(f.Root, detector))) { file.SetLength(detector.Bytes); }
            await f.Runtime.PrewarmAsync(A, () => true, token);
            f.Clock.Advance(f.Idle - TimeSpan.FromTicks(1));
            Device.DuringDetector = () =>
            {
                if (overlap) { f.Clock.Advance(TimeSpan.FromTicks(1)); }
                Assert.Single(Device.Sessions);
            };
            Assert.True(await f.Runtime.ContainsSpeechAsync(Input, token));
            if (overlap) { f.Clock.Advance(f.Idle - TimeSpan.FromTicks(1)); }
            Assert.Single(Device.Sessions);
            f.Clock.Advance(TimeSpan.FromTicks(1));
            Assert.Empty(Device.Sessions);
            f.Clock.Advance(TimeSpan.FromDays(1));
            if (f.Runtime.Status.Model != null || Device.Sessions.Count != 0)
            {
                failures.Add($"{pref} overlap={overlap}, loaded={f.Runtime.Status.Model}");
            }
        }
        Assert.True(failures.Count == 0, string.Join(" | ", failures));
    }
}
