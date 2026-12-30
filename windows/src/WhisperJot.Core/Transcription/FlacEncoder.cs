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

using System.Buffers.Binary;
using System.Diagnostics.CodeAnalysis;
using System.Security.Cryptography;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;

namespace WhisperJot.Core.Transcription;

/// <summary>
/// Encodes the session's PCM master (16 kHz mono s16le) as FLAC for upload,
/// typically about half the bytes of WAV. Noisy audio can approach PCM size.
/// </summary>
/// <remarks>
/// A deliberately small encoder: fixed block size, the fixed predictors of
/// order 0–4, partitioned Rice coding with 4-bit parameters, and constant or
/// verbatim subframes where those are smaller. That gets most of FLAC's gain on
/// speech without LPC. Bit layout per RFC 9639 (checked 2026-10-21): the frame
/// header, subframe types, residual partitioning, the unary convention (zeros
/// ended by a one), CRC-8 (x^8+x^2+x+1) over the header and CRC-16
/// (x^16+x^15+x^2+1) over the frame. Lossless, so a retry re-encodes the same
/// bytes from the master.
/// </remarks>
public sealed class FlacEncoder : IAudioEncoder
{
    /// <summary>Samples per frame: within the streamable subset for 16 kHz.</summary>
    internal const int BlockSize = 4096;

    private const int BitsPerSample = 16;
    private const int MaxPartitionOrder = 4;

    /// <summary>The highest 4-bit Rice parameter; 0b1111 is the escape code.</summary>
    private const int MaxRiceParameter = 14;

    /// <inheritdoc/>
    public async Task<AudioUpload> EncodeAsync(string pcmPath, CancellationToken cancellationToken)
    {
        var pcm = await File.ReadAllBytesAsync(pcmPath, cancellationToken).ConfigureAwait(false);
        return Upload(pcm, cancellationToken);
    }

    // Gemini audio guide (2026-12-30): 20 MB total despite the 100 MB general
    // input guide. Split only if needed, from the same unmodified PCM snapshot.
    internal static async Task<AudioUpload[]> EncodeInlineAsync(string pcmPath, CancellationToken cancellationToken)
    {
        var pcm = await File.ReadAllBytesAsync(pcmPath, cancellationToken).ConfigureAwait(false);
        var whole = Upload(pcm, cancellationToken);
        try
        {
            AudioLimits.CheckInlineRequest(whole.Data.Length, TranscriptionProvider.Gemini);
            return [whole];
        }
        catch (TranscriptionException e) when (AudioLimits.IsLimit(e))
        {
            var cut = QuietBoundary(pcm) * sizeof(short);
            return [Upload(pcm.AsSpan(0, cut), cancellationToken), Upload(pcm.AsSpan(cut), cancellationToken)];
        }
    }

    // As on Mac, prefer the centre of the quietest 100 ms within five
    // seconds of halfway. Work in samples until the final byte slice.
    private static int QuietBoundary(ReadOnlySpan<byte> pcm)
    {
        const int Window = FileLayout.SampleRate / 10;
        const int Radius = FileLayout.SampleRate * 5;
        var middle = pcm.Length / sizeof(short) / 2;
        var best = middle;
        var minimum = long.MaxValue;
        for (var start = middle - Radius; start + Window <= middle + Radius; start += Window)
        {
            long energy = 0;
            for (var i = start; i < start + Window; i++)
            {
                var sample = BinaryPrimitives.ReadInt16LittleEndian(pcm[(i * sizeof(short))..]);
                energy += sample * sample;
            }
            if (energy < minimum)
            {
                minimum = energy;
                best = start + Window / 2;
            }
        }
        return best;
    }

    private static AudioUpload Upload(ReadOnlySpan<byte> pcm, CancellationToken cancellationToken) =>
        new(Encode(pcm, cancellationToken), "audio/flac", "audio.flac");

    /// <summary>Encodes raw s16le mono samples at the master's sample rate.</summary>
    internal static byte[] Encode(ReadOnlySpan<byte> pcm) => Encode(pcm, CancellationToken.None);

    [SuppressMessage("Security", "CA5351:Do not use broken cryptographic algorithms",
        Justification = "STREAMINFO's integrity checksum is MD5 by format definition (RFC 9639); nothing relies on it for security.")]
    private static byte[] Encode(ReadOnlySpan<byte> pcm, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        var sampleCount = pcm.Length / 2;
        var samples = new int[Math.Min(BlockSize, sampleCount)];
        var writer = new BitWriter(pcm.Length / 2 + 1024);
        WriteStreamInfo(writer, sampleCount, MD5.HashData(pcm[..(sampleCount * 2)]));
        var frame = 0;
        for (var start = 0; start < sampleCount; start += BlockSize, frame++)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var block = samples.AsSpan(0, Math.Min(BlockSize, sampleCount - start));
            for (var i = 0; i < block.Length; i++)
            {
                block[i] = BinaryPrimitives.ReadInt16LittleEndian(pcm[((start + i) * sizeof(short))..]);
            }
            WriteFrame(writer, block, frame);
        }
        return writer.ToArray();
    }

    private static void WriteStreamInfo(BitWriter writer, long sampleCount, ReadOnlySpan<byte> md5)
    {
        writer.WriteBytes("fLaC"u8);
        writer.Write(1, 1);   // last metadata block
        writer.Write(0, 7);   // STREAMINFO
        writer.Write(34, 24); // payload length
        writer.Write(BlockSize, 16);
        writer.Write(BlockSize, 16);
        writer.Write(0, 24);  // min frame size: unknown
        writer.Write(0, 24);  // max frame size: unknown
        writer.Write(FileLayout.SampleRate, 20);
        writer.Write(0, 3);   // channels - 1
        writer.Write(BitsPerSample - 1, 5);
        writer.Write((ulong)sampleCount, 36);
        writer.WriteBytes(md5);
    }

    private static void WriteFrame(BitWriter writer, ReadOnlySpan<int> block, int frameNumber)
    {
        var frameStart = writer.ByteLength;
        writer.Write(0b1111_1111_1111_100, 15); // sync
        writer.Write(0, 1);                     // fixed block size
        var uncommonSize = block.Length != BlockSize;
        writer.Write(uncommonSize ? 0b0111 : 0b1100, 4); // 4096, or "16-bit size - 1 follows"
        writer.Write(0b0101, 4);                // 16 kHz
        writer.Write(0b0000, 4);                // mono
        writer.Write(0b100, 3);                 // 16 bits per sample
        writer.Write(0, 1);                     // reserved
        WriteCodedNumber(writer, (uint)frameNumber);
        if (uncommonSize)
        {
            writer.Write(block.Length - 1, 16);
        }
        writer.Write(Crc8(writer.Bytes[frameStart..]), 8);

        WriteSubframe(writer, block);

        writer.AlignToByte();
        writer.Write(Crc16(writer.Bytes[frameStart..]), 16);
    }

    /// <summary>The UTF-8-like coded frame number (frame numbers fit in 31 bits).</summary>
    private static void WriteCodedNumber(BitWriter writer, uint value)
    {
        if (value < 0x80)
        {
            writer.Write(value, 8);
            return;
        }
        var continuation = value switch
        {
            < 0x800 => 1,
            < 0x1_0000 => 2,
            < 0x20_0000 => 3,
            < 0x400_0000 => 4,
            _ => 5,
        };
        var leadMarker = (0xFF00u >> (continuation + 1)) & 0xFF; // 110…, 1110…, …
        writer.Write(leadMarker | (value >> (6 * continuation)), 8);
        for (var i = continuation - 1; i >= 0; i--)
        {
            writer.Write(0x80 | ((value >> (6 * i)) & 0x3F), 8);
        }
    }

    private static void WriteSubframe(BitWriter writer, ReadOnlySpan<int> block)
    {
        if (IsConstant(block))
        {
            writer.Write(0, 1);
            writer.Write(0b000000, 6);
            writer.Write(0, 1);
            writer.WriteSigned(block[0], BitsPerSample);
            return;
        }

        var verbatimBits = (long)block.Length * BitsPerSample;
        var bestOrder = -1;
        var bestBits = verbatimBits;
        Span<int> residual = new int[block.Length];
        for (var order = 0; order <= 4 && order < block.Length; order++)
        {
            ComputeResidual(block, order, residual);
            var bits = (long)order * BitsPerSample + PlanResidual(residual[order..], block.Length, order, apply: null);
            if (bits < bestBits)
            {
                bestBits = bits;
                bestOrder = order;
            }
        }

        writer.Write(0, 1);
        if (bestOrder < 0)
        {
            writer.Write(0b000001, 6); // verbatim
            writer.Write(0, 1);
            foreach (var sample in block)
            {
                writer.WriteSigned(sample, BitsPerSample);
            }
            return;
        }
        writer.Write(0b001000 | bestOrder, 6); // fixed predictor of this order
        writer.Write(0, 1);                    // no wasted bits
        for (var i = 0; i < bestOrder; i++)
        {
            writer.WriteSigned(block[i], BitsPerSample); // warm-up samples
        }
        ComputeResidual(block, bestOrder, residual);
        PlanResidual(residual[bestOrder..], block.Length, bestOrder, apply: writer);
    }

    private static bool IsConstant(ReadOnlySpan<int> block)
    {
        for (var i = 1; i < block.Length; i++)
        {
            if (block[i] != block[0])
            {
                return false;
            }
        }
        return true;
    }

    /// <summary>Residuals of the fixed predictor of <paramref name="order"/>, from index <paramref name="order"/> on.</summary>
    private static void ComputeResidual(ReadOnlySpan<int> x, int order, Span<int> residual)
    {
        for (var n = order; n < x.Length; n++)
        {
            residual[n] = order switch
            {
                0 => x[n],
                1 => x[n] - x[n - 1],
                2 => x[n] - (2 * x[n - 1]) + x[n - 2],
                3 => x[n] - (3 * x[n - 1]) + (3 * x[n - 2]) - x[n - 3],
                _ => x[n] - (4 * x[n - 1]) + (6 * x[n - 2]) - (4 * x[n - 3]) + x[n - 4],
            };
        }
    }

    /// <summary>
    /// Picks the cheapest partition order and per-partition Rice parameters for
    /// <paramref name="residual"/>, returns the coded size in bits, and writes
    /// the coded residual when <paramref name="apply"/> is given.
    /// </summary>
    private static long PlanResidual(ReadOnlySpan<int> residual, int blockSize, int predictorOrder, BitWriter? apply)
    {
        var bestOrder = 0;
        var bestBits = long.MaxValue;
        for (var partitionOrder = 0; partitionOrder <= MaxPartitionOrder; partitionOrder++)
        {
            // The block must split evenly, and every partition must outlast the warm-up.
            if (blockSize % (1 << partitionOrder) != 0 || (blockSize >> partitionOrder) <= predictorOrder)
            {
                break;
            }
            var bits = 6L; // method + partition order
            foreach (var (from, count) in Partitions(blockSize, predictorOrder, partitionOrder))
            {
                bits += 4 + RiceCost(residual.Slice(from, count), BestParameter(residual.Slice(from, count)));
            }
            if (bits < bestBits)
            {
                bestBits = bits;
                bestOrder = partitionOrder;
            }
        }

        if (apply is not null)
        {
            apply.Write(0b00, 2); // Rice, 4-bit parameters
            apply.Write(bestOrder, 4);
            foreach (var (from, count) in Partitions(blockSize, predictorOrder, bestOrder))
            {
                var part = residual.Slice(from, count);
                var parameter = BestParameter(part);
                apply.Write(parameter, 4);
                foreach (var value in part)
                {
                    apply.WriteRice(Fold(value), parameter);
                }
            }
        }
        return bestBits;
    }

    private static IEnumerable<(int From, int Count)> Partitions(int blockSize, int predictorOrder, int partitionOrder)
    {
        var size = blockSize >> partitionOrder;
        var from = 0;
        for (var p = 0; p < 1 << partitionOrder; p++)
        {
            var count = p == 0 ? size - predictorOrder : size;
            yield return (from, count);
            from += count;
        }
    }

    /// <summary>The Rice parameter from the mean folded value, refined against its neighbours.</summary>
    private static int BestParameter(ReadOnlySpan<int> values)
    {
        if (values.IsEmpty)
        {
            return 0;
        }
        ulong sum = 0;
        foreach (var value in values)
        {
            sum += Fold(value);
        }
        var mean = sum / (ulong)values.Length;
        var guess = mean == 0 ? 0 : Math.Min(MaxRiceParameter, 63 - System.Numerics.BitOperations.LeadingZeroCount(mean));
        var best = guess;
        var bestCost = RiceCost(values, guess);
        foreach (var candidate in new[] { guess - 1, guess + 1 })
        {
            if (candidate is >= 0 and <= MaxRiceParameter && RiceCost(values, candidate) is var cost && cost < bestCost)
            {
                best = candidate;
                bestCost = cost;
            }
        }
        return best;
    }

    private static long RiceCost(ReadOnlySpan<int> values, int parameter)
    {
        long bits = (long)values.Length * (parameter + 1);
        foreach (var value in values)
        {
            bits += (long)(Fold(value) >> parameter);
        }
        return bits;
    }

    /// <summary>Signed to unsigned: 2x for x ≥ 0, −2x − 1 below.</summary>
    private static ulong Fold(int value) => value >= 0 ? (ulong)value << 1 : ((ulong)(-(long)value) << 1) - 1;

    private static uint Crc8(ReadOnlySpan<byte> data)
    {
        uint crc = 0;
        foreach (var b in data)
        {
            crc ^= b;
            for (var i = 0; i < 8; i++)
            {
                crc = (crc & 0x80) != 0 ? ((crc << 1) ^ 0x07) & 0xFF : (crc << 1) & 0xFF;
            }
        }
        return crc;
    }

    private static uint Crc16(ReadOnlySpan<byte> data)
    {
        uint crc = 0;
        foreach (var b in data)
        {
            crc ^= (uint)b << 8;
            for (var i = 0; i < 8; i++)
            {
                crc = (crc & 0x8000) != 0 ? ((crc << 1) ^ 0x8005) & 0xFFFF : (crc << 1) & 0xFFFF;
            }
        }
        return crc;
    }

    /// <summary>Big-endian bit packing into a growing buffer.</summary>
    private sealed class BitWriter(int capacity)
    {
        private byte[] _buffer = new byte[Math.Max(capacity, 64)];
        private int _length;
        private ulong _pending;
        private int _pendingBits;

        /// <summary>Whole bytes written so far (the CRCs start at a byte boundary).</summary>
        public int ByteLength => _length;

        /// <summary>The whole bytes written so far.</summary>
        public ReadOnlySpan<byte> Bytes => _buffer.AsSpan(0, _length);

        public void Write(long value, int bits) => Write((ulong)value, bits);

        public void Write(uint value, int bits) => Write((ulong)value, bits);

        public void Write(ulong value, int bits)
        {
            // Split wide writes so the 64-bit accumulator never overflows.
            if (bits > 32)
            {
                Write(value >> 32, bits - 32);
                bits = 32;
            }
            _pending = (_pending << bits) | (value & ((1UL << bits) - 1));
            _pendingBits += bits;
            while (_pendingBits >= 8)
            {
                _pendingBits -= 8;
                Push((byte)(_pending >> _pendingBits));
            }
            _pending &= (1UL << _pendingBits) - 1;
        }

        public void WriteSigned(int value, int bits) => Write((ulong)(uint)value, bits);

        /// <summary>Unary quotient (zeros ended by a one), then the low <paramref name="parameter"/> bits.</summary>
        public void WriteRice(ulong folded, int parameter)
        {
            var quotient = folded >> parameter;
            while (quotient >= 32)
            {
                Write(0, 32);
                quotient -= 32;
            }
            Write(1, (int)quotient + 1);
            if (parameter > 0)
            {
                Write(folded, parameter);
            }
        }

        public void WriteBytes(ReadOnlySpan<byte> bytes)
        {
            foreach (var b in bytes)
            {
                Write(b, 8);
            }
        }

        public void AlignToByte()
        {
            if (_pendingBits > 0)
            {
                Write(0, 8 - _pendingBits);
            }
        }

        public byte[] ToArray()
        {
            AlignToByte();
            return _buffer.AsSpan(0, _length).ToArray();
        }

        private void Push(byte value)
        {
            if (_length == _buffer.Length)
            {
                Array.Resize(ref _buffer, _buffer.Length * 2);
            }
            _buffer[_length++] = value;
        }
    }
}
