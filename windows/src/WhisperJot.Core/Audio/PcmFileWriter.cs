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

using System.Runtime.InteropServices;
using WhisperJot.Core.Storage;

namespace WhisperJot.Core.Audio;

/// <summary>
/// Writes the session's master recording: raw 16 kHz mono s16le with no header.
/// </summary>
/// <remarks>
/// Header-less on purpose. A WAV or CAF header carries sizes that are only valid
/// once the file is closed, so a crash mid-recording leaves a file that claims
/// to be empty. A raw file is valid after every write, and its duration is its
/// size (see <see cref="FileLayout.EstimatedDuration"/>). The stream is
/// unbuffered, so each write reaches the OS page cache immediately: if this
/// process dies, the words already spoken are still on disk.
/// Not thread-safe; owned by the capture's writer thread.
/// </remarks>
public sealed class PcmFileWriter : IDisposable
{
    private readonly FileStream _stream;
    private float _peakRms;

    /// <summary>Creates <paramref name="path"/>, which must not exist yet: a session never appends to another's audio.</summary>
    public PcmFileWriter(string path)
        : this(new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.Read, bufferSize: 0))
    {
    }

    internal PcmFileWriter(FileStream stream) => _stream = stream;

    /// <summary>False if a failed append could not be rolled back to the last complete packet.</summary>
    public bool CanContinue { get; private set; } = true;

    /// <summary>Samples written so far.</summary>
    public long FramesWritten { get; private set; }

    /// <summary>Audio length written so far.</summary>
    public TimeSpan Duration => TimeSpan.FromSeconds((double)FramesWritten / FileLayout.SampleRate);

    /// <summary>
    /// The loudest buffer actually written, on the same 0…1 level scale the
    /// meter uses: evidence from the disk, not from the meter.
    /// </summary>
    public float PeakLevel => AudioLevelCurve.LevelFromRms(_peakRms);

    /// <summary>Whether any buffer was written, so <see cref="PeakLevel"/> measured something.</summary>
    public bool HasMeasuredPeak => FramesWritten > 0;

    /// <summary>Appends <paramref name="samples"/>. Throws <see cref="IOException"/> when the disk refuses.</summary>
    public void Write(ReadOnlySpan<short> samples)
    {
        if (samples.IsEmpty)
        {
            return;
        }
        if (!CanContinue)
        {
            throw new IOException("The recording could not be restored after a failed write.");
        }
        try
        {
            _stream.Write(MemoryMarshal.AsBytes(samples));
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // A failed append can leave even half a sample behind. Restore both
            // length and position before permitting another packet (Microsoft
            // Learn, FileStream.SetLength and Position, checked 2026-12-30).
            CanContinue = false;
            var committed = FramesWritten * sizeof(short);
            _stream.SetLength(committed);
            _stream.Position = committed;
            CanContinue = true;
            throw;
        }
        FramesWritten += samples.Length;
        _peakRms = Math.Max(_peakRms, AudioLevelCurve.Rms(samples));
    }

    /// <summary>Flushes to the device once, at the end, and closes the file.</summary>
    public void Dispose()
    {
        try
        {
            _stream.Flush(flushToDisk: true);
        }
        finally
        {
            _stream.Dispose();
        }
    }
}
