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

namespace WhisperJot.Core.Tests.Audio;

public sealed class AudioLevelCurveTests
{
    [Fact]
    public void The_shipping_thresholds_in_decibels()
    {
        // −58 dBFS is quieter than an occupied room, which is why noise breaks the energy gates.
        Assert.Equal(-58.4, AudioLevelCurve.DbfsFromLevel(0.06f), 1);
        Assert.Equal(-54.6, AudioLevelCurve.DbfsFromLevel(0.08f), 1);
    }

    [Fact]
    public void Only_the_meter_is_full_at_minus_21_dB()
    {
        Assert.Equal(-20.8, AudioLevelCurve.DbfsFromLevel(1.0f), 1);
        Assert.Equal(-20.8, AudioLevelCurve.SaturationDbfs, 1);
        // A loud voice in a loud room: capped, the two read as equally loud.
        Assert.Equal(-10, AudioLevelCurve.DbfsFromLevel(AudioLevelCurve.LevelFromRms(0.3162f)), 1);
        Assert.Equal(1, AudioLevelCurve.Meter(AudioLevelCurve.LevelFromRms(0.3162f)));
    }

    [Theory]
    [InlineData(0.01f)]
    [InlineData(0.06f)]
    [InlineData(0.08f)]
    [InlineData(0.25f)]
    [InlineData(0.5f)]
    [InlineData(0.99f)]
    public void Level_and_rms_round_trip(float level)
    {
        Assert.Equal(level, AudioLevelCurve.LevelFromRms(AudioLevelCurve.RmsFromLevel(level)), 0.0005f);
    }

    [Fact]
    public void Silence_is_finite_and_floored()
    {
        Assert.Equal(0, AudioLevelCurve.LevelFromRms(0));
        Assert.Equal(AudioLevelCurve.FloorDbfs, AudioLevelCurve.DbfsFromLevel(0));
        Assert.True(double.IsFinite(AudioLevelCurve.DbfsFromLevel(0)));
    }

    [Fact]
    public void Level_is_monotonic_in_rms()
    {
        var previous = -1f;
        for (var step = 0; step <= 100; step++)
        {
            var level = AudioLevelCurve.LevelFromRms(step / 400f);
            Assert.True(level >= previous);
            previous = level;
        }
    }

    [Fact]
    public void Rms_of_pcm_samples()
    {
        Assert.Equal(0, AudioLevelCurve.Rms([]));
        Assert.Equal(0, AudioLevelCurve.Rms([0, 0, 0]));
        Assert.Equal(0.5f, AudioLevelCurve.Rms([16384, -16384]), 0.0001f);
    }
}

public sealed class NoiseFloorEstimatorTests
{
    [Fact]
    public void The_floor_is_unknown_until_enough_samples()
    {
        var estimator = new NoiseFloorEstimator();
        for (var i = 0; i < NoiseFloorEstimator.MinimumSamples - 1; i++)
        {
            estimator.Ingest(0.2f);
            Assert.Null(estimator.FloorDb);
        }
        estimator.Ingest(0.2f);
        Assert.NotNull(estimator.FloorDb);
    }

    [Fact]
    public void The_floor_converges_when_speech_starts_at_sample_zero()
    {
        var estimator = new NoiseFloorEstimator();
        const float QuietRoom = 0.02f;
        for (var i = 0; i < 40; i++)
        {
            estimator.Ingest(i % 4 == 3 ? QuietRoom : 0.7f); // the gaps between words are the room
        }
        Assert.Equal(AudioLevelCurve.DbfsFromLevel(QuietRoom), estimator.FloorDb!.Value, 0.5);
        Assert.True(estimator.MeasuredSnr > 30);
    }

    [Fact]
    public void A_loud_room_produces_low_separation()
    {
        var estimator = new NoiseFloorEstimator();
        for (var i = 0; i < 20; i++)
        {
            estimator.Ingest(0.4f);
        }
        estimator.Ingest(0.5f);
        Assert.True(estimator.MeasuredSnr < 8);
    }

    [Fact]
    public void A_single_outlier_does_not_set_the_floor()
    {
        var estimator = new NoiseFloorEstimator();
        estimator.Ingest(0.0f); // one dropout
        for (var i = 0; i < 30; i++)
        {
            estimator.Ingest(0.3f);
        }
        Assert.Equal(AudioLevelCurve.DbfsFromLevel(0.3f), estimator.FloorDb!.Value, 0.5);
    }

    [Fact]
    public void The_peak_tracks_the_loudest_sample()
    {
        var estimator = new NoiseFloorEstimator();
        foreach (var level in new[] { 0.1f, 0.9f, 0.3f })
        {
            estimator.Ingest(level);
        }
        Assert.Equal(AudioLevelCurve.DbfsFromLevel(0.9f), estimator.PeakDb, 3);
    }

    [Fact]
    public void The_window_is_bounded()
    {
        var estimator = new NoiseFloorEstimator(capacity: 16);
        for (var i = 0; i < 16; i++)
        {
            estimator.Ingest(0.01f); // an old, quiet room
        }
        for (var i = 0; i < 16; i++)
        {
            estimator.Ingest(0.4f); // someone turned on a fan
        }
        Assert.Equal(AudioLevelCurve.DbfsFromLevel(0.4f), estimator.FloorDb!.Value, 0.5);
    }
}
