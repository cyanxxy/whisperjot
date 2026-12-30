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
using WhisperJot.Core.Storage;
using WhisperJot.Core.Tests.Session;

namespace WhisperJot.Platform.Windows;

public sealed partial class WasapiCapture
{
    // Microsoft IAudioCaptureClient.GetBuffer and _AUDCLNT_BUFFERFLAGS,
    // reviewed 2026-12-26. Substitute the endpoint, event and COM memory.
    private enum Flags : uint { AUDCLNT_BUFFERFLAGS_DATA_DISCONTINUITY = 1, AUDCLNT_BUFFERFLAGS_SILENT = 2 }
    private int _discontinuities;

    private sealed class Format
    {
        public int wFormatTag, nChannels, nSamplesPerSec, wBitsPerSample, nBlockAlign, nAvgBytesPerSec;
    }

    private sealed class Device(int mask, int[] lengths)
    {
        internal Device Capture => this;
        internal int PacketIndex { get; private set; }
        private short[]? _leased;
        internal void Wait(uint milliseconds) => Assert.Equal(100u, milliseconds);

        internal void GetNextPacketSize(out uint frames) =>
            frames = PacketIndex < lengths.Length ? (uint)lengths[PacketIndex] : 0;

        internal short[] GetBuffer(out uint available, out uint flags)
        {
            Assert.Null(_leased);
            available = (uint)lengths[PacketIndex];
            flags = (uint)((mask >> (2 * PacketIndex)) & 3);
            // A silent packet deliberately has nonzero backing memory.
            _leased = Enumerable.Repeat((short)(8000 + PacketIndex), (int)available).ToArray();
            return _leased;
        }

        internal void ReleaseBuffer(uint available)
        {
            Assert.NotNull(_leased);
            Assert.Equal(_leased.Length, (int)available);
            Array.Fill(_leased, (short)-50);
            _leased = null;
            PacketIndex++;
        }
    }

    internal static void VerifyFormat()
    {
        /* format */
        Assert.Equal(1, format.wFormatTag);
        Assert.Equal(1, format.nChannels);
        Assert.Equal(16000, format.nSamplesPerSec);
        Assert.Equal(16, format.wBitsPerSample);
        Assert.Equal(2, format.nBlockAlign);
        Assert.Equal(32000, format.nAvgBytesPerSec);
    }

    /* pump */

    internal async Task<(AudioCaptureResult Summary, int Glitches)> CaptureFlagsAsync(
        string path, int mask, int[] lengths, CancellationToken token)
    {
        var device = new Device(mask, lengths);
        _writer = new PcmFileWriter(path);
        _stopRequested = true; // pump the final pending group
        Assert.True(Pump(device));
        Assert.Equal(lengths.Length, device.PacketIndex);
        _packets.Writer.TryComplete();
        _writerTask = WriteLoopAsync();
        await _writerTask.WaitAsync(token);
        var summary = await StopAsync();
        return (summary, _discontinuities);
    }
}

public sealed class PacketTests
{
    [Fact]
    public void The_OS_request_matches_the_writer_format() => WasapiCapture.VerifyFormat();

    [Fact]
    public async Task Silent_packets_become_zeroes_and_the_reported_count_is_exact()
    {
        var token = TestContext.Current.CancellationToken;
        using var sandbox = new CoordinatorHarness();
        Directory.CreateDirectory(sandbox.Sandbox);
        int[] lengths = [1, 1599, 1600, 3200, 3200];
        for (int mask = 0; mask < 256; mask++)
        {
            var capture = new WasapiCapture(NullLogger.Instance, sandbox.Time);
            string path = Path.Combine(sandbox.Sandbox, $"frames-{mask}.pcm");
            var (result, glitches) = await capture.CaptureFlagsAsync(path, mask, lengths, token);
            var expected = new List<short>();
            var markers = new List<double>();
            int missed = 0;
            for (int i = 0; i < lengths.Length; i++)
            {
                int flags = (mask >> (2 * i)) & 3;
                if (i != 0 && (flags & 1) != 0)
                {
                    missed++;
                    markers.Add(expected.Count / 16000.0);
                }
                expected.AddRange(Enumerable.Repeat((short)((flags & 2) != 0 ? 0 : 8000 + i), lengths[i]));
            }
            Assert.Equal(missed, glitches);
            Assert.Equal(markers, result.GapMarkers);
            Assert.False(result.LostOpeningAudio);
            Assert.Equal(expected.Count, result.FramesWritten);
            var pcm = await File.ReadAllBytesAsync(path, token);
            Assert.Equal(expected.ToArray(), MemoryMarshal.Cast<byte, short>(pcm).ToArray());
        }
    }

    [Fact]
    public async Task A_midstream_discontinuity_survives_to_the_missing_words_notice()
    {
        var token = TestContext.Current.CancellationToken;
        int[] lengths = [1, 1599, 1600, 3200, 3200];
        int gaps = 0, notices = 0;
        for (int code = 0; code < 16; code++)
        {
            int mask = 0;
            var expected = new List<double>();
            for (int packet = 0; packet < 4; packet++)
            {
                if ((code & (1 << packet)) == 0) { continue; }
                mask |= 1 << (packet * 2);
                if (packet > 0) { expected.Add(lengths.Take(packet).Sum() / 16000.0); }
            }
            using var h = new CoordinatorHarness();
            var warnings = new List<MissingWords>();
            h.Coordinator.WordsMissing += (_, e) => warnings.Add(e.Why);
            Assert.True(h.Handle(HotkeyIntent.Begin));
            h.Pump();
            string folder = h.Coordinator.ActiveSessionFolder!;
            var capture = new WasapiCapture(NullLogger.Instance, h.Time);
            var (summary, glitches) = await capture.CaptureFlagsAsync(FileLayout.AudioPcm(folder), mask, lengths, token);
            Assert.Equal(expected.Count, glitches);
            h.Capture.Result = summary;
            h.Handle(HotkeyIntent.Finalize);
            h.Settle();
            Assert.Equal("clean", h.Inserter.InsertedText);
            if (!CoordinatorHarness.ReadMeta(folder)!.GapMarkers.SequenceEqual(expected)) { gaps++; }
            if (expected.Count == 0 ? warnings.Count != 0 : warnings is not [MissingWords.MicrophoneDroppedOut]) { notices++; }
        }
        Assert.True(gaps == 0 && notices == 0, $"glitches: {gaps}/16 wrong marker sets, {notices}/16 wrong warning outcomes");
    }
}
