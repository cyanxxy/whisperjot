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
using Microsoft.Extensions.Logging.Abstractions;
using WhisperJot.Core.Audio;

namespace WhisperJot.Platform.Windows;

public sealed partial class WasapiCapture
{
    private static void CheckWrite() { }

    internal static async Task<(byte[] Sent, AudioCaptureResult? Result)> CollectAsync(
        string path, short[] samples, bool close, FileStream? stream = null, int expectedFailures = 0)
    {
        var capture = new WasapiCapture(NullLogger.Instance, TimeProvider.System)
        {
            _captureThread = null,
            _writer = stream is null ? new PcmFileWriter(path) : new PcmFileWriter(stream),
        };
        int failures = 0;
        capture.WriteFailed += (_, _) => failures++;
        using var output = new MemoryStream();
        capture._sink = bytes => output.Write(bytes.Span);
        for (int offset = 0; offset < samples.Length; offset += 1600)
        {
            int length = Math.Min(1600, samples.Length - offset);
            short[] packet = ArrayPool<short>.Shared.Rent(length);
            samples.AsSpan(offset, length).CopyTo(packet);
            if (!capture._packets.Writer.TryWrite(new Packet(packet, length)))
            {
                throw new InvalidOperationException("packet refused");
            }
        }
        capture._packets.Writer.Complete();
        capture._writerTask = capture.WriteLoopAsync();
        await capture._writerTask;
        if (!close)
        {
            File.WriteAllBytes(Path.Combine(Path.GetDirectoryName(path)!, "sent.pcm"), output.ToArray());
            Console.WriteLine($"AT_SINK {Environment.ProcessId}");
            Console.ReadLine();
            GC.KeepAlive(capture);
            throw new InvalidOperationException("unexpected continuation past exit boundary");
        }
        var result = await capture.StopAsync();
        if (failures != expectedFailures) { throw new InvalidOperationException($"unexpected terminal faults: {failures}"); }
        if (!capture._stopRequested) { throw new InvalidOperationException("stop was not requested"); }
        return (output.ToArray(), result);
    }
}
