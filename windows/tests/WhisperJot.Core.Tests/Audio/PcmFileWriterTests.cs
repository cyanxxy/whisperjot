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

using WhisperJot.Core.Audio;
using WhisperJot.Core.Storage;

namespace WhisperJot.Core.Tests.Audio;

public sealed class PcmFileWriterTests : IDisposable
{
    private readonly string _folder = Path.Combine(Path.GetTempPath(), $"whisperjot-pcm-{Guid.NewGuid():N}");

    public PcmFileWriterTests() => Directory.CreateDirectory(_folder);

    public void Dispose() => Directory.Delete(_folder, recursive: true);

    [Fact]
    public void Samples_are_on_disk_before_the_file_is_closed()
    {
        var path = FileLayout.AudioPcm(_folder);
        using var writer = new PcmFileWriter(path);
        writer.Write(new short[16_000]); // one second

        // As a crashed process would leave it: still open, never flushed explicitly.
        using var reader = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
        Assert.Equal(32_000, reader.Length);
        Assert.Equal(TimeSpan.FromSeconds(1), FileLayout.EstimatedDuration(path));
    }

    [Fact]
    public void Samples_are_little_endian_16_bit()
    {
        var path = FileLayout.AudioPcm(_folder);
        using (var writer = new PcmFileWriter(path))
        {
            writer.Write([0x0102, -2]);
        }
        Assert.Equal(new byte[] { 0x02, 0x01, 0xFE, 0xFF }, File.ReadAllBytes(path));
    }

    [Fact]
    public void Frames_duration_and_peak_track_what_was_written()
    {
        using var writer = new PcmFileWriter(FileLayout.AudioPcm(_folder));
        Assert.False(writer.HasMeasuredPeak);
        writer.Write(new short[8_000]);
        writer.Write([16384, -16384]);

        Assert.Equal(8_002, writer.FramesWritten);
        Assert.Equal(TimeSpan.FromSeconds(8_002 / 16_000.0), writer.Duration);
        Assert.True(writer.HasMeasuredPeak);
        Assert.Equal(AudioLevelCurve.LevelFromRms(0.5f), writer.PeakLevel, 0.0001f);
    }

    [Fact]
    public void A_session_never_appends_to_existing_audio()
    {
        var path = FileLayout.AudioPcm(_folder);
        File.WriteAllBytes(path, [1, 2]);
        Assert.Throws<IOException>(() => new PcmFileWriter(path));
    }
}
