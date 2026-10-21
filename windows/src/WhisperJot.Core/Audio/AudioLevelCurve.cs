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

namespace WhisperJot.Core.Audio;

/// <summary>
/// The perceptual curve from linear RMS to the 0…1 level the pill draws and the
/// coordinator's thresholds are expressed in.
/// </summary>
public static class AudioLevelCurve
{
    /// <summary>Linear gain before the exponent.</summary>
    public const float Gain = 11f;

    /// <summary>Compresses loud speech so quiet speech still moves the meter.</summary>
    public const float Exponent = 0.65f;

    /// <summary>
    /// The bottom of the scale: quieter than any real microphone, so a
    /// digital-silence buffer has a finite dB value instead of −∞.
    /// </summary>
    public const double FloorDbfs = -120;

    /// <summary>Where the curve stops distinguishing louder from loudest (≈ −20.8 dBFS).</summary>
    public static double SaturationDbfs => 20 * Math.Log10(1 / (double)Gain);

    /// <summary>RMS (0…1 linear) to level (0…1).</summary>
    public static float LevelFromRms(float rms) =>
        rms <= 0 ? 0 : Math.Min(1f, MathF.Pow(Math.Min(rms * Gain, 1f), Exponent));

    /// <summary>
    /// Level to RMS. Exact inverse below saturation; at level 1 it returns the
    /// saturation RMS, which is a floor on the true value, not the value.
    /// </summary>
    public static float RmsFromLevel(float level) =>
        level <= 0 ? 0 : MathF.Pow(Math.Min(level, 1f), 1 / Exponent) / Gain;

    /// <summary>
    /// Level to dBFS: the space the noise-floor estimator works in, where
    /// "6 dB above the room" is a meaningful sentence and "0.02 above" is not.
    /// </summary>
    public static double DbfsFromLevel(float level)
    {
        var linear = RmsFromLevel(level);
        return linear <= 0 ? FloorDbfs : Math.Max(FloorDbfs, 20 * Math.Log10(linear));
    }

    /// <summary>The RMS of 16-bit PCM samples, on the 0…1 linear scale.</summary>
    public static float Rms(ReadOnlySpan<short> samples)
    {
        if (samples.IsEmpty)
        {
            return 0;
        }
        double sum = 0;
        foreach (var sample in samples)
        {
            double normalized = sample / 32768.0;
            sum += normalized * normalized;
        }
        return (float)Math.Sqrt(sum / samples.Length);
    }
}
