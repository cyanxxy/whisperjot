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

using WhisperJot.Core.Presentation;

namespace WhisperJot.Core.Tests.Presentation;

public sealed class SpringTests
{
    private static readonly TimeSpan Frame = TimeSpan.FromSeconds(1.0 / 60);

    public static TheoryData<double, double> Tokens => new()
    {
        { Spring.FastSpatial.Response, Spring.FastSpatial.Damping },
        { Spring.DefaultSpatial.Response, Spring.DefaultSpatial.Damping },
        { Spring.ExpressiveFastSpatial.Response, Spring.ExpressiveFastSpatial.Damping },
        { Spring.ExpressiveDefaultSpatial.Response, Spring.ExpressiveDefaultSpatial.Damping },
        { 0.2, 1.0 },
    };

    [Theory]
    [MemberData(nameof(Tokens))]
    public void It_starts_at_rest_and_settles_at_the_target_within_a_second(double response, double damping)
    {
        var spring = new Spring(response, damping);
        Assert.Equal(0, spring.Progress(TimeSpan.Zero));
        Assert.False(spring.IsSettled(TimeSpan.Zero));
        var elapsed = TimeSpan.Zero;
        while (!spring.IsSettled(elapsed))
        {
            elapsed += Frame;
            Assert.True(elapsed < TimeSpan.FromSeconds(1), "a pill that never settles never stops drawing");
        }
        Assert.Equal(1, spring.Progress(elapsed), 0.001);
    }

    [Fact]
    public void The_expressive_spring_overshoots_and_a_critically_damped_one_never_does()
    {
        var times = Enumerable.Range(0, 120).Select(i => i * Frame).ToList();
        Assert.True(times.Max(Spring.ExpressiveFastSpatial.Progress) > 1.05);
        Assert.True(times.Max(new Spring(0.2, 1).Progress) <= 1);
    }

    [Fact]
    public void Crossing_the_target_mid_swing_is_not_settled()
    {
        var spring = Spring.ExpressiveFastSpatial;
        var crossing = Enumerable.Range(1, 120).Select(i => i * Frame).First(t => spring.Progress(t) >= 1);
        Assert.False(spring.IsSettled(crossing));
    }
}
