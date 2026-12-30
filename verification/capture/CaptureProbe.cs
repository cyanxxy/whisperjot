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

using System.Buffers;
using System.Runtime.InteropServices;
using Microsoft.Extensions.Logging.Abstractions;
using WhisperJot.Core.Audio;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Session;
using WhisperJot.Core.Tests.Session;

namespace WhisperJot.Platform.Windows;

// The other half is extracted by probe.py from WasapiCapture.cs. No COM
// objects, capture thread or hardware. One packet always spans 100 ms.
public sealed partial class WasapiCapture
{
    private int _attempts;
    private int _failures;

    private void CheckWrite()
    {
        if ((_failures & (1 << _attempts++)) != 0)
        {
            throw new IOException("scripted write refusal");
        }
    }

    private void Enqueue(int first, int end)
    {
        for (int i = first; i < end; i++)
        {
            var samples = ArrayPool<short>.Shared.Rent(1600);
            samples.AsSpan(0, 1600).Fill((short)(1000 + i));
            Assert.True(_packets.Writer.TryWrite(new Packet(samples, 1600)));
        }
    }

    // Before the reopen, device packets [0, captured) have arrived but
    // only [0, written) have reached disk. Advance the capture thread from
    // the sink at that exact point. A real reopen keeps the writer alive.
    internal async Task<AudioCaptureResult> ReplayAsync(string path, int captured, int written, int failures,
        CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        _captureThread = null;
        _failures = failures;
        _writer = new PcmFileWriter(path);
        var sent = new List<byte>();
        int deliveries = 0;
        void Restart()
        {
            Reopen();
            Enqueue(captured, 10);
            Assert.True(_packets.Writer.TryComplete());
        }
        _sink = packet =>
        {
            sent.AddRange(packet.ToArray());
            // .NET 10 File.ReadAllBytes and ChannelReader.ReadAllAsync,
            // checked 2026-12-26. Observe the file before the next write.
            Assert.Equal(sent.ToArray(), File.ReadAllBytes(path));
            if (++deliveries == written && captured >= 0)
            {
                Restart();
            }
        };
        if (captured < 0)
        {
            Enqueue(0, 16);
            Assert.True(_packets.Writer.TryComplete());
        }
        else
        {
            Enqueue(0, captured);
            if (written == 0)
            {
                Restart();
            }
        }
        _writerTask = WriteLoopAsync();
        try
        {
            await _writerTask.WaitAsync(token);
        }
        finally
        {
            if (!_writerTask.IsCompletedSuccessfully)
            {
                _writer.Dispose();
            }
        }
        var result = await StopAsync();
        Assert.True(_stopRequested);
        Assert.Equal(sent.ToArray(), File.ReadAllBytes(path));
        Assert.Equal(sent.Count / 2, result.FramesWritten);
        return result;
    }
}

public sealed class CaptureVerificationTests
{
    [Fact]
    public async Task Written_prefix_matches_sink_for_every_failure_mask()
    {
        var token = TestContext.Current.CancellationToken;
        for (int mask = 0; mask < 64; mask++)
        {
            using var h = new CoordinatorHarness();
            var engine = new WasapiCapture(NullLogger.Instance, h.Time);
            int alerts = 0, levels = 0;
            engine.WriteFailed += (_, _) => alerts++;
            engine.LevelChanged += (_, _) => levels++;
            var path = Path.Combine(Directory.CreateDirectory(h.Sandbox).FullName, "audio.pcm");
            var result = await engine.ReplayAsync(path, -1, 0, mask, token);
            var expected = new List<short>();
            var gaps = new SortedSet<double>();
            int consecutive = 0;
            for (int packet = 0; packet < 16 && consecutive < 3; packet++)
            {
                if ((mask & (1 << packet)) != 0)
                {
                    gaps.Add(expected.Count / 16000.0);
                    consecutive++;
                }
                else
                {
                    expected.AddRange(Enumerable.Repeat((short)(1000 + packet), 1600));
                    consecutive = 0;
                }
            }
            Assert.Equal(consecutive == 3 ? 1 : 0, alerts);
            Assert.Equal(expected.Count / 1600, levels);
            Assert.Equal((mask & 1) != 0, result.LostOpeningAudio);
            Assert.Equal<double>(gaps, result.GapMarkers);
            var pcm = await File.ReadAllBytesAsync(path, token);
            Assert.Equal(expected.ToArray(), MemoryMarshal.Cast<byte, short>(pcm).ToArray());
        }
    }

    [Fact]
    public async Task Lost_leading_writes_warn_even_if_later_packets_succeed()
    {
        var violations = new List<string>();
        foreach (int mask in new[] { 0, 1, 3, 2, 6 })
        {
            foreach (bool partial in new[] { false, true })
            {
                using var h = new CoordinatorHarness();
                var engine = new WasapiCapture(NullLogger.Instance, h.Time);
                var told = new List<MissingWords>();
                h.Coordinator.WordsMissing += (_, e) => told.Add(e.Why);
                h.Transcription.Result = new("raw", "clean", "test", IsPartial: partial);
                Assert.True(h.Handle(HotkeyIntent.Begin));
                h.Pump();
                var folder = h.Coordinator.ActiveSessionFolder!;
                var result = await engine.ReplayAsync(WhisperJot.Core.Storage.FileLayout.AudioPcm(folder),
                    -1, 0, mask, TestContext.Current.CancellationToken);
                h.Capture.Result = result;
                h.Handle(HotkeyIntent.Finalize);
                h.Settle();
                Assert.Equal("clean", h.Inserter.InsertedText);
                var meta = CoordinatorHarness.ReadMeta(folder)!;
                Assert.Equal(result.GapMarkers, meta.GapMarkers);
                Assert.Equal(partial, meta.IsPartial);
                bool ok = partial ? told is [MissingWords.ModelStoppedEarly]
                    : mask == 0 ? told.Count == 0 : told is [MissingWords.MicrophoneDroppedOut];
                if (!ok)
                {
                    violations.Add($"mask={mask}, partial={partial}, gap={string.Join(",", result.GapMarkers)}, warnings={told.Count}");
                }
            }
        }
        Assert.True(violations.Count == 0, string.Join(" | ", violations));
    }

    [Fact]
    public async Task Reopen_follows_only_committed_packets_even_when_the_backlog_includes_refusals()
    {
        using var sandbox = new CoordinatorHarness();
        Directory.CreateDirectory(sandbox.Sandbox);
        foreach (int failed in new[] { 0, 1, 2 })
        {
            var engine = new WasapiCapture(NullLogger.Instance, sandbox.Time);
            var path = Path.Combine(sandbox.Sandbox, $"queued-{failed}.pcm");
            var result = await engine.ReplayAsync(path, 3, 0, 1 << failed, TestContext.Current.CancellationToken);
            Assert.Equal(14_400, result.FramesWritten);
            Assert.Equal(failed == 0, result.LostOpeningAudio);
            Assert.Equal<double>(new[] { failed / 10.0, 0.2 }.Distinct(), result.GapMarkers);
        }
    }

    [Fact]
    public Task Reopening_after_queued_audio_records_the_right_seam() =>
        CheckReopenAsync(false, TestContext.Current.CancellationToken);

    [Fact]
    public Task Reopening_after_queued_audio_warns_once() =>
        CheckReopenAsync(true, TestContext.Current.CancellationToken);

    private static async Task CheckReopenAsync(bool warnings, CancellationToken token)
    {
        var violations = new List<string>();
        for (int captured = 0; captured < 10; captured++)
        {
            for (int written = 0; written <= captured; written++)
            {
                using var h = new CoordinatorHarness();
                var engine = new WasapiCapture(NullLogger.Instance, h.Time);
                var told = new List<MissingWords>();
                h.Coordinator.WordsMissing += (_, e) => told.Add(e.Why);
                Assert.True(h.Handle(HotkeyIntent.Begin));
                h.Pump();
                var folder = h.Coordinator.ActiveSessionFolder!;
                var path = WhisperJot.Core.Storage.FileLayout.AudioPcm(folder);
                var result = await engine.ReplayAsync(path, captured, written, 0, token);
                Assert.Equal(16_000, result.FramesWritten);
                var pcm = await File.ReadAllBytesAsync(path, token);
                var expected = Enumerable.Range(0, 10).SelectMany(i => Enumerable.Repeat((short)(1000 + i), 1600));
                Assert.Equal(expected.ToArray(), MemoryMarshal.Cast<byte, short>(pcm).ToArray());
                h.Capture.Result = result;
                h.Capture.RaiseDeviceChanged("Microphone restarted — still recording");
                h.Pump();
                h.Handle(HotkeyIntent.Finalize);
                h.Settle();
                Assert.Equal("clean", h.Inserter.InsertedText);
                var meta = CoordinatorHarness.ReadMeta(folder)!;
                Assert.Equal(result.GapMarkers, meta.GapMarkers);
                bool ok = warnings
                    ? captured == 0 ? told.Count == 0 : told is [MissingWords.MicrophoneDroppedOut]
                    : result.GapMarkers is [double at] && at == captured / 10.0;
                if (!ok)
                {
                    violations.Add($"received={captured}, written={written}, gap={string.Join(",", result.GapMarkers)}, warnings={told.Count}");
                }
            }
        }
        Assert.True(violations.Count == 0, $"{violations.Count} of 55. " + string.Join(" | ", violations.Take(3)));
    }
}
