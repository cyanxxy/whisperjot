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
using System.Text;

namespace WhisperJot.Core.Transcription.Gguf;

/// <summary>What a GGUF file says it is, read from its header without loading it.</summary>
/// <param name="Architecture">The model family (<c>general.architecture</c>), or null when it does not say.</param>
/// <param name="Name">The publisher's name for it.</param>
/// <param name="License">The licence it names.</param>
/// <param name="Languages">The languages it declares, if any.</param>
public sealed record GgufHeader(string? Architecture, string? Name, string? License, IReadOnlyList<string> Languages)
{
    /// <summary>One metadata string. Vocabularies live in arrays, so nothing legitimate approaches this.</summary>
    internal const int MaxStringBytes = 1 << 16;

    /// <summary>Metadata entries; the largest catalog model uses a few hundred.</summary>
    internal const int MaxEntries = 4_096;

    /// <summary>Entries in one metadata array: a vocabulary is the big one.</summary>
    internal const int MaxArray = 1 << 20;

    /// <summary>How far into the file the header may run, whatever the file claims.</summary>
    internal const long MaxHeaderBytes = 64L << 20;

    private const int MaxTensors = 200_000;

    /// <summary>
    /// Reads a file's header. The file is untrusted: every length is checked
    /// against a cap before anything is reserved for it. The layout is ggml's
    /// own (<c>gguf.h</c>), as the macOS app's GGUFHeader reads it.
    /// </summary>
    /// <param name="stream">The file, from its start.</param>
    /// <exception cref="InvalidDataException">It is not a GGUF file, or not a sane one; the message says which.</exception>
    public static GgufHeader Read(Stream stream)
    {
        ArgumentNullException.ThrowIfNull(stream);
        var reader = new Reader(stream);
        if (!reader.Bytes(4).SequenceEqual("GGUF"u8))
        {
            throw new InvalidDataException("it is not a GGUF file");
        }
        var version = reader.UInt32();
        // ggml refuses v1 itself; v2 and v3 share this layout.
        if (version is not (2 or 3))
        {
            throw new InvalidDataException($"it is GGUF version {version}, which this app cannot read");
        }
        var tensors = reader.Count(MaxTensors, "tensors");
        if (tensors == 0)
        {
            throw new InvalidDataException("it contains no model tensors");
        }
        uint alignment = 32;
        var keys = new HashSet<string>(StringComparer.Ordinal);
        var entries = reader.Count(MaxEntries, "metadata entries");
        var header = new GgufHeader(null, null, null, []);
        for (var i = 0; i < entries; i++)
        {
            var key = reader.Text();
            if (key.Length == 0 || !keys.Add(key))
            {
                throw new InvalidDataException("it has an empty or repeated metadata key");
            }
            var type = reader.UInt32();
            if (key == "general.alignment")
            {
                if (type != 4 || !uint.IsPow2(alignment = reader.UInt32()))
                {
                    throw new InvalidDataException("its alignment is invalid");
                }
                continue;
            }
            header = (key, type) switch
            {
                ("general.architecture", StringType) => header with { Architecture = reader.Text() },
                ("general.name", StringType) => header with { Name = reader.Text() },
                ("general.license", StringType) => header with { License = reader.Text() },
                ("general.languages", ArrayType) => header with { Languages = reader.Texts() },
                _ => reader.Skip(type, header),
            };
        }
        reader.CheckTensors(tensors, alignment);
        return header;
    }

    private const uint StringType = 8;
    private const uint ArrayType = 9;

    private static int? Width(uint type) => type switch
    {
        0 or 1 or 7 => 1,
        2 or 3 => 2,
        4 or 5 or 6 => 4,
        10 or 11 or 12 => 8,
        _ => null,
    };

    private sealed class Reader(Stream stream)
    {
        private readonly byte[] _chunk = new byte[MaxStringBytes];
        private long _consumed;

        public ReadOnlySpan<byte> Bytes(int count)
        {
            Claim(count);
            var span = _chunk.AsSpan(0, count);
            try
            {
                stream.ReadExactly(span);
            }
            catch (EndOfStreamException e)
            {
                throw new InvalidDataException("it ends in the middle of its header", e);
            }
            return span;
        }

        public uint UInt32() => BinaryPrimitives.ReadUInt32LittleEndian(Bytes(4));

        // transcribe.cpp af4ea6d, gguf.h and gguf.cpp (checked 2026-12-30).
        // Each descriptor names an aligned slice of the data after the last
        // descriptor. Validate the slices without allocating or reading weights.
        public void CheckTensors(int count, long alignment)
        {
            var names = new HashSet<string>(StringComparer.Ordinal);
            long Aligned(long size) => checked(size + (alignment - 1)) & -alignment;
            try
            {
                long offset = 0;
                for (var i = 0; i < count; i++)
                {
                    var name = Encoding.UTF8.GetString(Bytes(Count(63, "bytes of tensor name")));
                    if (name.Length == 0 || !names.Add(name))
                    {
                        throw new InvalidDataException("it has an empty or repeated tensor name");
                    }
                    var dimensions = UInt32();
                    if (dimensions > 4)
                    {
                        throw new InvalidDataException("a tensor has too many dimensions");
                    }
                    long elements = 1, row = 1;
                    for (var d = 0; d < dimensions; d++)
                    {
                        var length = BinaryPrimitives.ReadInt64LittleEndian(Bytes(8));
                        if (length < 0)
                        {
                            throw new InvalidDataException("a tensor has a negative dimension");
                        }
                        elements = checked(elements * length);
                        if (d == 0)
                        {
                            row = length;
                        }
                    }
                    var (block, bytes) = BlockSize(UInt32());
                    if (row % block != 0 || BinaryPrimitives.ReadInt64LittleEndian(Bytes(8)) != offset)
                    {
                        throw new InvalidDataException("a tensor has an invalid shape or offset");
                    }
                    offset = checked(offset + Aligned(elements / block * bytes));
                }
                if (offset == 0 || (stream.CanSeek && stream.Length - Aligned(_consumed) < offset))
                {
                    throw new InvalidDataException("its tensor data is missing or incomplete");
                }
            }
            catch (OverflowException e)
            {
                throw new InvalidDataException("its tensors are too large", e);
            }
        }

        // ggml_type and type_traits, ggml.h, ggml.c and ggml-common.h at
        // af4ea6d (2026-12-30). Removed formats have no block size.
        private static (int Elements, int Bytes) BlockSize(uint type) => type switch
        {
            0 or 26 => (1, 4), 1 or 25 or 30 => (1, 2), 24 or 43 => (1, 1), 27 or 28 => (1, 8),
            2 or 20 => (32, 18), 3 => (32, 20), 6 => (32, 22), 7 => (32, 24), 8 => (32, 34), 9 => (32, 36),
            10 => (256, 84), 11 => (256, 110), 12 => (256, 144), 13 => (256, 176), 14 => (256, 210),
            15 => (256, 292), 16 or 35 => (256, 66), 17 => (256, 74), 18 => (256, 98), 19 => (256, 50),
            21 => (256, 110), 22 => (256, 82), 23 => (256, 136), 29 => (256, 56), 34 => (256, 54),
            39 => (32, 17), 40 => (64, 36), 41 => (128, 18), 42 => (64, 18),
            _ => throw new InvalidDataException($"it contains an unsupported tensor type {type}"),
        };

        /// <summary>A 64-bit count, refused beyond <paramref name="limit"/> before it sizes anything.</summary>
        public int Count(int limit, string what)
        {
            var raw = BinaryPrimitives.ReadUInt64LittleEndian(Bytes(8));
            return raw <= (ulong)limit ? (int)raw : throw new InvalidDataException($"it claims {raw} {what}");
        }

        public string Text() => Encoding.UTF8.GetString(Bytes(Count(MaxStringBytes, "bytes of text")));

        public List<string> Texts()
        {
            var type = UInt32();
            var count = Count(MaxArray, "array entries");
            var texts = new List<string>();
            for (var i = 0; i < count; i++)
            {
                if (type == StringType)
                {
                    texts.Add(Text());
                }
                else
                {
                    SkipBytes(Width(type) ?? throw Unknown(type));
                }
            }
            return texts;
        }

        /// <summary>Steps over a value, returning <paramref name="header"/> unchanged.</summary>
        public GgufHeader Skip(uint type, GgufHeader header)
        {
            switch (type)
            {
                case StringType:
                    SkipBytes(Count(MaxStringBytes, "bytes of text"));
                    break;
                case ArrayType:
                    SkipArray();
                    break;
                default:
                    SkipBytes(Width(type) ?? throw Unknown(type));
                    break;
            }
            return header;
        }

        private void SkipArray()
        {
            var type = UInt32();
            var count = Count(MaxArray, "array entries");
            if (type != StringType)
            {
                SkipBytes((Width(type) ?? throw Unknown(type)) * (long)count);
                return;
            }
            for (var i = 0; i < count; i++)
            {
                SkipBytes(Count(MaxStringBytes, "bytes of text"));
            }
        }

        private void SkipBytes(long count)
        {
            while (count > 0)
            {
                count -= Bytes((int)Math.Min(count, _chunk.Length)).Length;
            }
        }

        private void Claim(int count)
        {
            _consumed += count;
            if (_consumed > MaxHeaderBytes)
            {
                throw new InvalidDataException("its header never ends");
            }
        }

        private static InvalidDataException Unknown(uint type) => new($"it holds metadata of unknown type {type}");
    }
}
