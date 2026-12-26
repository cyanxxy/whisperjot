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
using System.Security.Cryptography;
using WhisperJot.Core.Audio;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Transcription;

/// <summary>
/// Round-trips through a small independent decoder for the subset the encoder
/// writes, checking every CRC and the STREAMINFO MD5. (The encoder was also
/// checked against ffmpeg's decoder when it was written.)
/// </summary>
public sealed class FlacEncoderTests
{
    private static byte[] Pcm(IEnumerable<int> samples)
    {
        var list = samples.ToList();
        var bytes = new byte[list.Count * 2];
        for (var i = 0; i < list.Count; i++)
        {
            BinaryPrimitives.WriteInt16LittleEndian(bytes.AsSpan(i * 2), (short)list[i]);
        }
        return bytes;
    }

    private static IEnumerable<int> Speechlike(int count, int seed)
    {
        var random = new Random(seed);
        double phase = 0;
        for (var i = 0; i < count; i++)
        {
            phase += 2 * Math.PI * (180 + (60 * Math.Sin(i / 4000.0))) / 16_000;
            var envelope = 0.5 + (0.5 * Math.Sin(i / 1300.0));
            yield return (int)Math.Clamp((9000 * envelope * Math.Sin(phase)) + random.Next(-300, 300), short.MinValue, short.MaxValue);
        }
    }

    [Fact]
    public async Task Every_sample_value_survives_capture_and_each_upload_encoding()
    {
        var token = TestContext.Current.CancellationToken;
        // An odd stride permutes all 16-bit values. The last sample also
        // forces a one-sample FLAC block. Repeat around packet boundaries.
        var samples = Enumerable.Range(0, 65_537).Select(i => unchecked((short)(i * 257))).ToArray();
        var expected = Pcm(samples.Select(s => (int)s));
        foreach (var size in new[] { 1600, 4095, 4096, 4097 })
        {
            var path = Path.Combine(Path.GetTempPath(), $"whisperjot-verify-{Guid.NewGuid():N}.pcm");
            try
            {
                using (var writer = new PcmFileWriter(path))
                using (var reader = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                {
                    // .NET 10 Stream.ReadExactly, checked 2026-12-26. Observe
                    // each committed prefix before the writer closes or flushes.
                    var observed = new byte[expected.Length];
                    for (var start = 0; start < samples.Length; start += size)
                    {
                        var count = Math.Min(size, samples.Length - start);
                        writer.Write(samples.AsSpan(start, count));
                        Assert.Equal(start + count, writer.FramesWritten);
                        Assert.Equal(writer.FramesWritten * 2, reader.Length);
                        reader.ReadExactly(observed.AsSpan(start * 2, count * 2));
                    }
                    Assert.Equal(expected, observed);
                }
                var raw = await new RawPcmEncoder().EncodeAsync(path, token);
                var wav = await new WavEncoder().EncodeAsync(path, token);
                var flac = await new FlacEncoder().EncodeAsync(path, token);
                Assert.Equal(expected, raw.Data.ToArray());
                Assert.Equal(expected.Length, BinaryPrimitives.ReadInt32LittleEndian(wav.Data.Span[40..]));
                Assert.Equal(expected, wav.Data[44..].ToArray());
                Assert.Equal(expected, MiniFlacDecoder.Decode(flac.Data.ToArray()));
            }
            finally
            {
                File.Delete(path);
            }
        }
    }

    [Fact]
    public void Speech_round_trips_losslessly_and_is_smaller_than_WAV()
    {
        var pcm = Pcm(Speechlike(16_000 * 3, seed: 1));
        var flac = FlacEncoder.Encode(pcm);
        Assert.Equal(pcm, MiniFlacDecoder.Decode(flac));
        Assert.True(flac.Length < pcm.Length * 0.8, $"{flac.Length} bytes for {pcm.Length} of PCM");
    }

    [Fact]
    public void Silence_and_a_short_last_frame_round_trip()
    {
        var pcm = Pcm(Enumerable.Repeat(0, FlacEncoder.BlockSize + 777));
        Assert.Equal(pcm, MiniFlacDecoder.Decode(FlacEncoder.Encode(pcm)));
    }

    [Fact]
    public void Extreme_values_round_trip()
    {
        var samples = Enumerable.Range(0, 9000).Select(i => (i % 3) switch { 0 => short.MinValue, 1 => short.MaxValue, _ => 0 });
        var pcm = Pcm(samples);
        Assert.Equal(pcm, MiniFlacDecoder.Decode(FlacEncoder.Encode(pcm)));
    }

    [Fact]
    public void White_noise_falls_back_to_verbatim_and_still_round_trips()
    {
        var random = new Random(7);
        var pcm = Pcm(Enumerable.Range(0, 20_000).Select(_ => random.Next(short.MinValue, short.MaxValue)));
        Assert.Equal(pcm, MiniFlacDecoder.Decode(FlacEncoder.Encode(pcm)));
    }

    [Fact]
    public void Empty_audio_is_a_valid_stream_with_no_frames()
    {
        Assert.Empty(MiniFlacDecoder.Decode(FlacEncoder.Encode([])));
    }

    [Fact]
    public async Task The_upload_is_labelled_FLAC()
    {
        var path = Path.Combine(Path.GetTempPath(), $"whisperjot-flac-{Guid.NewGuid():N}.pcm");
        await File.WriteAllBytesAsync(path, Pcm(Speechlike(4000, seed: 2)), TestContext.Current.CancellationToken);
        try
        {
            var upload = await new FlacEncoder().EncodeAsync(path, TestContext.Current.CancellationToken);
            Assert.Equal("audio/flac", upload.MimeType);
            Assert.Equal("audio.flac", upload.FileName);
            Assert.Equal("fLaC"u8.ToArray(), upload.Data[..4].ToArray());
        }
        finally
        {
            File.Delete(path);
        }
    }

    /// <summary>A decoder for exactly what the encoder writes: mono, 16-bit, constant/verbatim/fixed, 4-bit Rice.</summary>
    [System.Diagnostics.CodeAnalysis.SuppressMessage("Security", "CA5351:Do not use broken cryptographic algorithms",
        Justification = "Verifies FLAC's format-defined MD5 checksum.")]
    internal static class MiniFlacDecoder
    {
        public static byte[] Decode(byte[] flac)
        {
            var reader = new BitReader(flac);
            Assert.Equal("fLaC"u8.ToArray(), flac[..4]);
            reader.Skip(32);
            Assert.Equal(1u, reader.Read(1)); // last metadata block
            Assert.Equal(0u, reader.Read(7)); // STREAMINFO
            Assert.Equal(34u, reader.Read(24));
            reader.Skip(16 + 16 + 24 + 24);
            Assert.Equal(16_000u, reader.Read(20));
            Assert.Equal(0u, reader.Read(3));
            Assert.Equal(15u, reader.Read(5));
            var total = (long)reader.Read64(36);
            var md5 = flac.AsSpan(reader.BytePosition, 16).ToArray();
            reader.Skip(128);

            var output = new List<short>((int)total);
            var frame = 0u;
            while (output.Count < total)
            {
                var start = reader.BytePosition;
                Assert.Equal(0b1111_1111_1111_100u, reader.Read(15));
                Assert.Equal(0u, reader.Read(1));
                var sizeCode = reader.Read(4);
                Assert.Equal(0b0101u, reader.Read(4));
                Assert.Equal(0u, reader.Read(4));
                Assert.Equal(0b100u, reader.Read(3));
                Assert.Equal(0u, reader.Read(1));
                Assert.Equal(frame, ReadCodedNumber(reader));
                var blockSize = sizeCode == 0b1100 ? 4096 : sizeCode == 0b0111 ? (int)reader.Read(16) + 1 : throw new InvalidDataException("size code");
                Assert.Equal(Crc(flac.AsSpan(start, reader.BytePosition - start), 8, 0x07), reader.Read(8));

                var block = new int[blockSize];
                Assert.Equal(0u, reader.Read(1));
                var type = reader.Read(6);
                Assert.Equal(0u, reader.Read(1)); // no wasted bits
                if (type == 0)
                {
                    Array.Fill(block, reader.ReadSigned(16));
                }
                else if (type == 1)
                {
                    for (var i = 0; i < blockSize; i++)
                    {
                        block[i] = reader.ReadSigned(16);
                    }
                }
                else
                {
                    var order = (int)(type - 0b001000);
                    Assert.InRange(order, 0, 4);
                    for (var i = 0; i < order; i++)
                    {
                        block[i] = reader.ReadSigned(16);
                    }
                    ReadResidual(reader, block, order);
                    Restore(block, order);
                }
                reader.AlignToByte();
                Assert.Equal(Crc(flac.AsSpan(start, reader.BytePosition - start), 16, 0x8005), reader.Read(16));
                output.AddRange(block.Select(sample => checked((short)sample)));
                frame++;
            }
            Assert.Equal(flac.Length, reader.BytePosition);

            var pcm = new byte[output.Count * 2];
            for (var i = 0; i < output.Count; i++)
            {
                BinaryPrimitives.WriteInt16LittleEndian(pcm.AsSpan(i * 2), output[i]);
            }
            Assert.Equal(md5, MD5.HashData(pcm));
            return pcm;
        }

        private static void ReadResidual(BitReader reader, int[] block, int order)
        {
            Assert.Equal(0u, reader.Read(2));
            var partitionOrder = (int)reader.Read(4);
            var size = block.Length >> partitionOrder;
            var n = order;
            for (var p = 0; p < 1 << partitionOrder; p++)
            {
                var parameter = (int)reader.Read(4);
                Assert.NotEqual(0b1111, parameter);
                var count = p == 0 ? size - order : size;
                for (var i = 0; i < count; i++)
                {
                    var quotient = 0u;
                    while (reader.Read(1) == 0)
                    {
                        quotient++;
                    }
                    var folded = ((ulong)quotient << parameter) | (parameter > 0 ? reader.Read(parameter) : 0);
                    block[n++] = (folded & 1) == 0 ? (int)(folded >> 1) : -(int)(folded >> 1) - 1;
                }
            }
        }

        private static void Restore(int[] x, int order)
        {
            for (var n = order; n < x.Length; n++)
            {
                x[n] += order switch
                {
                    0 => 0,
                    1 => x[n - 1],
                    2 => (2 * x[n - 1]) - x[n - 2],
                    3 => (3 * x[n - 1]) - (3 * x[n - 2]) + x[n - 3],
                    _ => (4 * x[n - 1]) - (6 * x[n - 2]) + (4 * x[n - 3]) - x[n - 4],
                };
            }
        }

        private static uint ReadCodedNumber(BitReader reader)
        {
            var first = reader.Read(8);
            if (first < 0x80)
            {
                return first;
            }
            var continuation = 0;
            for (var mask = 0x40u; (first & mask) != 0; mask >>= 1)
            {
                continuation++;
            }
            var value = first & (0x3Fu >> continuation);
            for (var i = 0; i < continuation; i++)
            {
                value = (value << 6) | (reader.Read(8) & 0x3F);
            }
            return value;
        }

        private static uint Crc(ReadOnlySpan<byte> data, int width, uint polynomial)
        {
            uint crc = 0;
            var top = 1u << (width - 1);
            var mask = (1u << width) - 1;
            foreach (var b in data)
            {
                crc ^= (uint)b << (width - 8);
                for (var i = 0; i < 8; i++)
                {
                    crc = ((crc & top) != 0 ? (crc << 1) ^ polynomial : crc << 1) & mask;
                }
            }
            return crc;
        }
    }

    private sealed class BitReader(byte[] data)
    {
        private long _bit;

        public int BytePosition => (int)(_bit / 8);

        public uint Read(int bits) => (uint)Read64(bits);

        public ulong Read64(int bits)
        {
            ulong value = 0;
            for (var i = 0; i < bits; i++, _bit++)
            {
                value = (value << 1) | (uint)((data[_bit / 8] >> (7 - (int)(_bit % 8))) & 1);
            }
            return value;
        }

        public int ReadSigned(int bits)
        {
            var raw = Read(bits);
            return (int)(raw << (32 - bits)) >> (32 - bits);
        }

        public void Skip(int bits) => _bit += bits;

        public void AlignToByte() => _bit = (_bit + 7) / 8 * 8;
    }
}
