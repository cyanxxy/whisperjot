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
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Transcription;

public sealed class WavEncoderTests
{
    [Fact]
    public void Silence_is_a_playable_wave_exactly_that_long()
    {
        var wave = WavEncoder.Silence(TimeSpan.FromSeconds(0.25));

        // 16-bit mono: two bytes per sample.
        var expectedBytes = FileLayout.SampleRate / 4 * 2;
        Assert.Equal("RIFF"u8.ToArray(), wave[..4]);
        Assert.Equal("data"u8.ToArray(), wave[36..40]);
        Assert.Equal(expectedBytes, BinaryPrimitives.ReadInt32LittleEndian(wave.AsSpan(40)));
        Assert.Equal(44 + expectedBytes, wave.Length);
        Assert.All(wave[44..], sample => Assert.Equal(0, sample));
    }
}
