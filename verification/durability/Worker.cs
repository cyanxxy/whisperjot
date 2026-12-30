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
using System.Runtime.InteropServices;
using WhisperJot.Core.Audio;
using WhisperJot.Core.History;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Tests.Audio;
using WhisperJot.Core.Transcription;
using Decoder = WhisperJot.Core.Tests.Transcription.FlacEncoderTests.MiniFlacDecoder;

namespace WhisperJot.Platform.Windows;

internal sealed class Worker : ITranscriptionService
{
    private int _calls;
    private byte[]? _raw;
    private byte[]? _encoded;

    public async Task<TranscriptionResult> TranscribeAsync(string path, TimeSpan duration, DictationContext context, CancellationToken token)
    {
        _calls++;
        _raw = await File.ReadAllBytesAsync(path, token);
        var upload = await new FlacEncoder().EncodeAsync(path, token);
        _encoded = upload.Data.ToArray();
        return new TranscriptionResult("read", "read", "fixture");
    }

    private static short[] Samples(int frames) =>
        Enumerable.Range(0, frames).Select(i => unchecked((short)(i * 257 + 19))).ToArray();

    private static async Task RecordAsync(string root, int frames, bool close)
    {
        var layout = new FileLayout(root);
        var meta = new SessionMeta { Id = Guid.NewGuid(), StartedAt = DateTimeOffset.UnixEpoch, Status = SessionStatus.Recording };
        var folder = layout.MakeSessionFolder(meta.Id, meta.StartedAt);
        SessionMetaFile.Write(meta, folder);
        var (sent, result) = await WasapiCapture.CollectAsync(FileLayout.AudioPcm(folder), Samples(frames), close);
        if (result?.FramesWritten != frames) { throw new InvalidDataException("frame count"); }
        SessionMetaFile.Write(meta with { Status = SessionStatus.Recorded, AudioDurationSeconds = result.Duration.TotalSeconds }, folder);
        await File.WriteAllBytesAsync(Path.Combine(folder, "sent.pcm"), sent);
        Console.WriteLine("CLOSED");
    }

    private static async Task RecoverAsync(string root)
    {
        foreach (var path in Directory.GetDirectories(root).Order(StringComparer.Ordinal))
        {
            var layout = new FileLayout(path);
            var folder = Directory.GetDirectories(layout.RecordingsRoot).Single();
            var sent = await File.ReadAllBytesAsync(Path.Combine(folder, "sent.pcm"));
            var expected = Samples(sent.Length / 2);
            var history = new HistoryStore(layout);
            var worker = new Worker();
            var scanner = new RecoveryScanner(history, worker, () => 0, () => TranscriptionProvider.Gemini);
            await scanner.ScanAndRecoverAsync();
            await scanner.ScanAndRecoverAsync();
            var row = history.Records().Single();
            var master = await File.ReadAllBytesAsync(FileLayout.AudioPcm(folder));
            bool ok = sent.AsSpan().SequenceEqual(MemoryMarshal.AsBytes(expected.AsSpan()))
                && worker._calls == 1 && row.Status == SessionStatus.Recovered && row.DisplayText == "read"
                && sent.AsSpan().SequenceEqual(master) && sent.AsSpan().SequenceEqual(worker._raw)
                && Decoder.Decode(worker._encoded!).AsSpan().SequenceEqual(sent);
            Console.WriteLine($"PCM {Path.GetFileName(path)} frames={sent.Length / 2} onDisk={master.Length / 2} ok={ok}");
            if (!ok) { Environment.ExitCode = 1; }
        }
    }

    private static async Task PartialAsync(string root)
    {
        // Inject one IOException after a known prefix of packet 2, then
        // permit packet 3. No system fault or full disk is required.
        Directory.CreateDirectory(root);
        int affected = 0, misaligned = 0, batchChanges = 0;
        var samples = Samples(4800);
        int[] cuts = [0, 1, 2, 3, 511, 512, 1599, 1600, 1601, 3197, 3198, 3199];
        foreach (int cut in cuts)
        {
            var path = Path.Combine(root, $"partial-{cut}.pcm");
            var stream = new PartialWriteStream(path, cut);
            var (sent, result) = await WasapiCapture.CollectAsync(path, samples, true, stream);
            var raw = await File.ReadAllBytesAsync(path);
            var pcm = MemoryMarshal.AsBytes(samples.AsSpan()).ToArray();
            byte[] expected = [.. pcm[..3200], .. pcm[6400..]];
            if (stream.Calls != 3 || result is not { FramesWritten: 3200 } || !result.GapMarkers.SequenceEqual([0.1])
                || !sent.AsSpan().SequenceEqual(expected))
            {
                throw new InvalidOperationException($"unexpected packet accounting at {cut}");
            }
            var upload = await new FlacEncoder().EncodeAsync(path, CancellationToken.None);
            var decoded = Decoder.Decode(upload.Data.ToArray());
            if (!decoded.AsSpan().SequenceEqual(raw.AsSpan(0, raw.Length & ~1)))
            {
                throw new InvalidDataException($"batch disagrees with the complete frames at {cut}");
            }
            if (!decoded.AsSpan().SequenceEqual(sent)) { batchChanges++; }
            if (!raw.AsSpan().SequenceEqual(sent)) { affected++; }
            if (raw.Length % 2 == 1 && !raw.AsSpan(raw.Length - 1 - 4, 4).SequenceEqual(sent.AsSpan(6400 - 4, 4))) { misaligned++; }
        }
        var damaged = Path.Combine(root, "rollback.pcm");
        var broken = new PartialWriteStream(damaged, 1, refuseRollback: true);
        var (prefix, summary) = await WasapiCapture.CollectAsync(damaged, samples, true, broken, expectedFailures: 1);
        var bytes = await File.ReadAllBytesAsync(damaged);
        if (broken.Calls != 2 || summary is not { FramesWritten: 1600 } || !summary.GapMarkers.SequenceEqual([0.1])
            || bytes.Length != 3201 || !bytes.AsSpan(0, 3200).SequenceEqual(prefix))
        {
            throw new InvalidDataException("A failed rollback must immediately end writes at the last committed packet.");
        }
        Console.WriteLine($"PCM partial write: {affected} divergent of {cuts.Length}, {misaligned} odd-byte tails, {batchChanges} altered FLAC uploads");
        if (affected != 0) { Environment.ExitCode = 1; }
    }

    internal static async Task Main(string[] args)
    {
        switch (args[0])
        {
            case "record": await RecordAsync(args[1], int.Parse(args[2], CultureInfo.InvariantCulture), args[3] == "1"); break;
            case "recover": await RecoverAsync(args[1]); break;
            case "partial": await PartialAsync(args[1]); break;
            default: throw new InvalidOperationException(args[0]);
        }
    }
}
