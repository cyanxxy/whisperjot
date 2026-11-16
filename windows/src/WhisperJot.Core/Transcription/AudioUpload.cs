// Copyright 2026 Google LLC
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
using WhisperJot.Core.Storage;

namespace WhisperJot.Core.Transcription;

/// <summary>Encoded audio, ready for a request body. Engines never see files.</summary>
/// <param name="Data">The encoded bytes.</param>
/// <param name="MimeType">The type the API is told, such as "audio/wav".</param>
/// <param name="FileName">The file name for multipart uploads.</param>
public sealed record AudioUpload(ReadOnlyMemory<byte> Data, string MimeType, string FileName);

/// <summary>Turns a session's PCM master into an upload, in memory.</summary>
/// <remarks>
/// The upload is derived data: a retry re-encodes from the master, which costs
/// milliseconds, so nothing but the master persists on disk.
/// </remarks>
public interface IAudioEncoder
{
    /// <summary>Encodes the 16 kHz mono s16le master at <paramref name="pcmPath"/>.</summary>
    Task<AudioUpload> EncodeAsync(string pcmPath, CancellationToken cancellationToken);
}

/// <summary>
/// The master as it is, for an engine on this PC: nothing is uploaded, so
/// nothing needs a container.
/// </summary>
public sealed class RawPcmEncoder : IAudioEncoder
{
    /// <summary>16-bit linear PCM, as RFC 2586 names it; the rate and channels are the master's.</summary>
    public const string MimeType = "audio/L16";

    /// <inheritdoc />
    public async Task<AudioUpload> EncodeAsync(string pcmPath, CancellationToken cancellationToken)
    {
        var pcm = await File.ReadAllBytesAsync(pcmPath, cancellationToken).ConfigureAwait(false);
        return new AudioUpload(pcm, MimeType, "audio.pcm");
    }
}

/// <summary>
/// Wraps the master in a canonical 44-byte RIFF header. WAV is what every
/// service accepts; ten minutes at 16 kHz mono is 19 MB. FLAC (about half the
/// size, and what the macOS app sends Gemini) is a later encoder behind the
/// same interface.
/// </summary>
public sealed class WavEncoder : IAudioEncoder
{
    private const int HeaderSize = 44;
    private const short Channels = 1;
    private const short BitsPerSample = 16;
    private const int SampleRate = FileLayout.SampleRate;

    /// <inheritdoc />
    public async Task<AudioUpload> EncodeAsync(string pcmPath, CancellationToken cancellationToken)
    {
        var pcm = await File.ReadAllBytesAsync(pcmPath, cancellationToken).ConfigureAwait(false);
        return new AudioUpload(Wrap(pcm), "audio/wav", "audio.wav");
    }

    /// <summary>
    /// <paramref name="duration"/> of silence as a WAV file, for opening the
    /// sound output before the first real sound needs it.
    /// </summary>
    public static byte[] Silence(TimeSpan duration) =>
        Wrap(new byte[(int)(duration.TotalSeconds * SampleRate) * (BitsPerSample / 8)]);

    /// <summary>Header plus samples. A trailing odd byte (a process killed mid-sample) is dropped.</summary>
    internal static byte[] Wrap(ReadOnlySpan<byte> pcm)
    {
        var length = pcm.Length & ~1;
        var blockAlign = Channels * BitsPerSample / 8;
        var output = new byte[HeaderSize + length];
        var header = output.AsSpan(0, HeaderSize);
        "RIFF"u8.CopyTo(header);
        BinaryPrimitives.WriteInt32LittleEndian(header[4..], 36 + length);
        "WAVE"u8.CopyTo(header[8..]);
        "fmt "u8.CopyTo(header[12..]);
        BinaryPrimitives.WriteInt32LittleEndian(header[16..], 16);
        BinaryPrimitives.WriteInt16LittleEndian(header[20..], 1); // WAVE_FORMAT_PCM
        BinaryPrimitives.WriteInt16LittleEndian(header[22..], Channels);
        BinaryPrimitives.WriteInt32LittleEndian(header[24..], SampleRate);
        BinaryPrimitives.WriteInt32LittleEndian(header[28..], SampleRate * blockAlign);
        BinaryPrimitives.WriteInt16LittleEndian(header[32..], (short)blockAlign);
        BinaryPrimitives.WriteInt16LittleEndian(header[34..], BitsPerSample);
        "data"u8.CopyTo(header[36..]);
        BinaryPrimitives.WriteInt32LittleEndian(header[40..], length);
        pcm[..length].CopyTo(output.AsSpan(HeaderSize));
        return output;
    }
}
