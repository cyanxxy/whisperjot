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
/// How loud the room is, from the levels a session has metered. Not
/// thread-safe; owned by the coordinator.
/// </summary>
public sealed class NoiseFloorEstimator
{
    /// <summary>Below this many samples the percentile is meaningless (~0.8 s at the ~10 Hz level rate).</summary>
    public const int MinimumSamples = 8;

    /// <summary>
    /// The floor is the quietest tenth of the session, not the minimum: a single
    /// anomalous buffer shouldn't define the room.
    /// </summary>
    public const double Percentile = 0.10;

    private readonly int _capacity;
    private readonly Queue<double> _samples;

    /// <summary>
    /// Creates an estimator remembering about 60 s of levels by default: a floor
    /// from nine minutes ago is not this room any more.
    /// </summary>
    public NoiseFloorEstimator(int capacity = 600)
    {
        _capacity = Math.Max(MinimumSamples, capacity);
        _samples = new Queue<double>(_capacity);
    }

    /// <summary>The loudest level heard, in dBFS.</summary>
    public double PeakDb { get; private set; } = AudioLevelCurve.FloorDbfs;

    /// <summary>How many levels have been ingested in total.</summary>
    public int SampleCount { get; private set; }

    /// <summary>Records one metered level (0…1).</summary>
    public void Ingest(float level)
    {
        var db = AudioLevelCurve.DbfsFromLevel(level);
        PeakDb = Math.Max(PeakDb, db);
        SampleCount++;
        if (_samples.Count == _capacity)
        {
            _samples.Dequeue();
        }
        _samples.Enqueue(db);
    }

    /// <summary>
    /// The room in dBFS: the 10th percentile of everything heard so far, or
    /// null before <see cref="MinimumSamples"/>.
    /// </summary>
    /// <remarks>
    /// A rolling low percentile rather than "the first N milliseconds": capture
    /// starts the instant the key goes down, which is exactly when a fast user
    /// is already speaking. Speech has gaps between words, so the percentile
    /// converges on the floor within a second or two even then.
    /// </remarks>
    public double? FloorDb
    {
        get
        {
            if (_samples.Count < MinimumSamples)
            {
                return null;
            }
            var sorted = _samples.Order().ToArray();
            var index = (int)Math.Round((sorted.Length - 1) * Percentile, MidpointRounding.AwayFromZero);
            return sorted[index];
        }
    }

    /// <summary>
    /// Peak minus floor: a lower bound on the true SNR, because the level curve
    /// saturates and loud speech understates its own peak. Biasing low means
    /// "noisy" is concluded more readily than "clean", and every consequence of
    /// "noisy" keeps audio rather than dropping it.
    /// </summary>
    public double? MeasuredSnr => FloorDb is double floor ? PeakDb - floor : null;
}
