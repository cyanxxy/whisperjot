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

namespace WhisperJot.Core.Presentation;

/// <summary>
/// A spring from 0 to 1, described as the macOS app describes its own
/// (<c>MotionTokens.swift</c>): how long one undamped swing takes, and how much
/// of it is damped away. The named springs are that file's tokens, so the two
/// apps move alike.
/// </summary>
/// <param name="Response">One undamped period, in seconds.</param>
/// <param name="Damping">1 never overshoots; lower overshoots more.</param>
public readonly record struct Spring(double Response, double Damping)
{
    /// <summary>How close to rest counts as there: less than a pixel of any pill.</summary>
    private const double Rest = 0.001;

    /// <summary>Small moves: hover, a collapse.</summary>
    public static Spring FastSpatial { get; } = new(0.17, 0.9);

    /// <summary>Ordinary moves and resizes.</summary>
    public static Spring DefaultSpatial { get; } = new(0.24, 0.9);

    /// <summary>Locking hands-free, success: a visible overshoot.</summary>
    public static Spring ExpressiveFastSpatial { get; } = new(0.22, 0.6);

    /// <summary>The pill appearing.</summary>
    public static Spring ExpressiveDefaultSpatial { get; } = new(0.32, 0.8);

    /// <summary>How far along the spring is; past 1 while it overshoots.</summary>
    /// <param name="elapsed">Time since it was let go.</param>
    public double Progress(TimeSpan elapsed)
    {
        var t = elapsed.TotalSeconds;
        if (t <= 0)
        {
            return 0;
        }
        var frequency = 2 * Math.PI / Response;
        var decay = Math.Exp(-Damping * frequency * t);
        if (Damping >= 1)
        {
            return 1 - (decay * (1 + (frequency * t)));
        }
        var ringing = frequency * Math.Sqrt(1 - (Damping * Damping));
        return 1 - (decay * (Math.Cos(ringing * t) + (Damping * frequency / ringing * Math.Sin(ringing * t))));
    }

    /// <summary>Whether the spring has come to rest, judged by its envelope: a crossing of 1 mid-swing is not rest.</summary>
    /// <param name="elapsed">Time since it was let go.</param>
    public bool IsSettled(TimeSpan elapsed)
    {
        var t = elapsed.TotalSeconds;
        var frequency = 2 * Math.PI / Response;
        var envelope = Damping >= 1
            ? 1 + (frequency * Math.Max(0, t))
            : 1 / Math.Sqrt(1 - (Damping * Damping));
        return t > 0 && envelope * Math.Exp(-Damping * frequency * t) < Rest;
    }
}
