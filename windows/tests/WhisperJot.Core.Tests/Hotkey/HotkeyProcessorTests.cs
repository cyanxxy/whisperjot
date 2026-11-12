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

using WhisperJot.Core.Hotkey;

namespace WhisperJot.Core.Tests.Hotkey;

public sealed class HotkeyProcessorTests
{
    private sealed record HotkeyVector(IReadOnlyList<Scenario> Scenarios);

    public sealed record Scenario(string Name, bool DoubleTapLockEnabled, double SpaceLockMinimumHold, IReadOnlyList<ScriptStep> Steps)
    {
        public override string ToString() => Name;
    }

    public sealed record ScriptStep(string? Event, double? At, int? SessionEndedPress, int? ResetPress, Expectation Expect);

    public sealed record Expectation(string? Intent, double? ArmTimer, bool DisarmTimer, bool IsSessionActive, bool IsKeyHeld, int Press);

    public static TheoryData<Scenario> Scenarios() =>
        [.. SharedVectors.Load<HotkeyVector>("hotkey-grammar.json").Scenarios];

    [Theory]
    [MemberData(nameof(Scenarios))]
    public void Scenario_matches_the_macOS_grammar(Scenario scenario)
    {
        var processor = new HotkeyProcessor
        {
            DoubleTapLockEnabled = scenario.DoubleTapLockEnabled,
            SpaceLockMinimumHold = TimeSpan.FromSeconds(scenario.SpaceLockMinimumHold),
        };

        for (var i = 0; i < scenario.Steps.Count; i++)
        {
            var step = scenario.Steps[i];
            HotkeyEffects effects;
            if (step.SessionEndedPress is int ended)
            {
                effects = processor.SessionEnded(ended);
            }
            else if (step.ResetPress is int reset)
            {
                processor.Reset(reset);
                effects = new HotkeyEffects { Press = processor.Press };
            }
            else
            {
                effects = processor.Handle(ParseEvent(step.Event), TimeSpan.FromSeconds(step.At ?? 0));
            }
            var where = $"step {i} ({step.Event ?? (step.ResetPress is null ? "sessionEnded" : "reset")})";

            Assert.True(ParseIntent(step.Expect.Intent) == effects.Intent, $"{where}: intent {effects.Intent}, expected {step.Expect.Intent}");
            Assert.True(ToTimeSpan(step.Expect.ArmTimer) == effects.ArmTimer, $"{where}: armTimer {effects.ArmTimer}");
            Assert.True(step.Expect.DisarmTimer == effects.DisarmTimer, $"{where}: disarmTimer {effects.DisarmTimer}");
            Assert.True(step.Expect.IsSessionActive == processor.IsSessionActive, $"{where}: isSessionActive {processor.IsSessionActive}");
            Assert.True(step.Expect.IsKeyHeld == processor.IsKeyHeld, $"{where}: isKeyHeld {processor.IsKeyHeld}");
            Assert.True(step.Expect.Press == effects.Press, $"{where}: press {effects.Press}");
        }
    }

    [Fact]
    public void Vector_covers_every_scenario_of_the_macOS_suite()
    {
        Assert.Equal(31, Scenarios().Count);
    }

    [Fact]
    public void Reset_after_a_refused_begin_returns_to_idle()
    {
        var processor = new HotkeyProcessor();
        processor.Handle(HotkeyEvent.HotkeyDown, TimeSpan.Zero);
        processor.Handle(HotkeyEvent.SpaceLock, TimeSpan.FromSeconds(0.5));
        processor.Reset(processor.Press);

        Assert.IsType<HotkeyPhase.Idle>(processor.Phase);
        Assert.Equal(HotkeyIntent.Begin, processor.Handle(HotkeyEvent.HotkeyDown, TimeSpan.FromSeconds(1)).Intent);
    }

    [Theory]
    [InlineData(HotkeyKey.RightControl)]
    [InlineData(HotkeyKey.RightAlt)]
    public void Modifier_keys_wait_before_space_means_lock(HotkeyKey key)
    {
        Assert.Equal(HotkeyTuning.ModifierSpaceLockDelay, key.SpaceLockMinimumHold());
    }

    private static HotkeyEvent ParseEvent(string? name) =>
        Enum.Parse<HotkeyEvent>(name ?? throw new InvalidDataException("Step has no event"), ignoreCase: true);

    private static HotkeyIntent? ParseIntent(string? name) =>
        name is null ? null : Enum.Parse<HotkeyIntent>(name, ignoreCase: true);

    private static TimeSpan? ToTimeSpan(double? seconds) => seconds is double s ? TimeSpan.FromSeconds(s) : null;
}
