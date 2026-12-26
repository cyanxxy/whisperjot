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
using WhisperJot.Core.Presentation;
using WhisperJot.Core.Session;
using static WhisperJot.Core.Session.DictationEvent;
using static WhisperJot.Core.Session.DictationState;

namespace WhisperJot.Core.Tests.Session;

public sealed class DictationStateMachineTests
{
    private sealed record StateMachineVector(
        IReadOnlyList<string> States, IReadOnlyList<string> Events, IReadOnlyList<VectorTransition> Transitions);

    private sealed record VectorTransition(string From, string On, string To);

    private static readonly StateMachineVector Vector = SharedVectors.Load<StateMachineVector>("state-machine.json");

    [Fact]
    public void Every_state_and_event_in_the_vector_is_known_here()
    {
        Assert.All(Vector.States, name => ParseState(name));
        Assert.All(Vector.Events, name => ParseEvent(name));
        Assert.Equal(28, Vector.States.Count);
        Assert.Equal(43, Vector.Events.Count);
    }

    [Fact]
    public void Transition_table_matches_the_macOS_implementation_exactly()
    {
        var legal = Vector.Transitions.ToDictionary(t => (t.From, t.On), t => t.To);
        foreach (var stateName in Vector.States)
        {
            foreach (var eventName in Vector.Events)
            {
                var next = DictationStateMachine.Transition(ParseState(stateName), ParseEvent(eventName));
                if (legal.TryGetValue((stateName, eventName), out var expected))
                {
                    Assert.True(next is not null, $"{stateName} + {eventName} should move to {expected}");
                    Assert.Equal(ParseState(expected), next);
                }
                else
                {
                    Assert.True(next is null, $"{stateName} + {eventName} should be ignored, got {next}");
                }
            }
        }
    }

    [Fact]
    public void Capture_handoff_and_listening_indicator_agree_for_every_state_triple()
    {
        var states = Vector.States.Select(ParseState).ToArray();
        var pill = new PillPresenter(() => "service", () => true, () => "key");
        foreach (var old in states)
        {
            var kind = pill.Present(old, null, SilenceReason.NoSpeech).Kind;
            Assert.Equal(old is Warming or Recording, kind is PillKind.Listening or PillKind.ListeningLocked);
            Assert.Equal(old is Recording { Locked: true }, kind == PillKind.ListeningLocked);
            foreach (var pending in new[] { false, true })
            {
                var keep = old is Recording { Locked: true } || (old is Warming && pending);
                Assert.Equal(!keep, HotkeySessionSync.ShouldResetGrammar(old, pending));
            }
            foreach (var next in states)
            {
                foreach (var live in states)
                {
                    var end = HotkeySessionSync.ShouldEndGrammarSession(old, next, live);
                    var expected = old is (Warming or Recording) && next is not (Warming or Recording) && live is not (Warming or Recording);
                    Assert.True(end == expected, $"{old} → {next}, now {live}");
                }
            }
        }
    }

    [Fact]
    public void Hold_speak_release_inserts()
    {
        var final = Run(new HotkeyBegin(), new EngineStarted(), new StopRecording(), new AudioFinalized(),
            new TranscriptReady(), new DictationEvent.Inserted());
        Assert.Equal(new Done(DictationOutcome.Inserted), final);
    }

    [Fact]
    public void Release_before_the_engine_starts_still_finalizes()
    {
        Assert.Equal(new Finalizing(), Run(new HotkeyBegin(), new StopRecording()));
    }

    [Fact]
    public void Mid_recording_engine_death_preserves_the_audio()
    {
        Assert.Equal(new Finalizing(), Run(new HotkeyBegin(), new EngineStarted(), new EngineFailed(DictationFailure.Audio)));
    }

    [Fact]
    public void Cannot_cancel_while_inserting()
    {
        Assert.Null(DictationStateMachine.Transition(new Inserting(), new Cancel()));
    }

    [Fact]
    public void Terminal_and_at_rest_are_classified()
    {
        DictationState[] atRest = [new Idle(), new Done(DictationOutcome.Inserted), new Cancelled(), new Failed(DictationFailure.Network)];
        DictationState[] running = [new Warming(), new Recording(false), new Recording(true), new Finalizing(), new Transcribing(), new Inserting()];

        Assert.All(atRest, state => Assert.True(state.IsAtRest));
        Assert.All(atRest.Skip(1), state => Assert.True(state.IsTerminal));
        Assert.False(new Idle().IsTerminal);
        Assert.All(running, state => Assert.False(state.IsAtRest));
    }

    /// <summary>
    /// Terminal means terminal for every event that belongs to the session that
    /// just ended: a late completion or a stray finalize must not revive it.
    /// </summary>
    [Fact]
    public void Terminal_states_ignore_the_events_of_the_session_that_ended()
    {
        DictationState[] terminal =
            [new Done(DictationOutcome.Inserted), new Cancelled(), new Failed(DictationFailure.Network)];
        DictationEvent[] events =
        [
            new StopRecording(), new TranscriptReady(), new DictationEvent.Inserted(),
            new AudioFinalized(), new LockIn(), new Cancel(),
        ];

        foreach (var state in terminal)
        {
            Assert.All(events, e => Assert.Null(DictationStateMachine.Transition(state, e)));
        }
    }

    /// <summary>
    /// The one exception, and the reason it is in the table: the next key press
    /// starts the next dictation from wherever the last one ended. The coordinator
    /// used to reach around the machine for this.
    /// </summary>
    [Fact]
    public void The_next_key_press_starts_over_from_any_terminal_state()
    {
        DictationState[] terminal =
        [
            new Done(DictationOutcome.Inserted), new Done(DictationOutcome.Silent),
            new Done(DictationOutcome.QueuedForRetry), new Cancelled(),
            new Failed(DictationFailure.Network), new Failed(DictationFailure.NoAudio),
        ];

        Assert.All(terminal, state =>
            Assert.Equal(new Warming(), DictationStateMachine.Transition(state, new HotkeyBegin())));
    }

    private static DictationState Run(params DictationEvent[] events) =>
        events.Aggregate((DictationState)new Idle(), (state, e) => DictationStateMachine.Transition(state, e) ?? state);

    private static DictationState ParseState(string name)
    {
        var (kind, payload) = Split(name);
        return kind switch
        {
            "idle" => new Idle(),
            "warming" => new Warming(),
            "recording" => new Recording(Locked: payload == "locked"),
            "finalizing" => new Finalizing(),
            "transcribing" => new Transcribing(),
            "inserting" => new Inserting(),
            "cancelled" => new Cancelled(),
            "done" => new Done(ParseEnum<DictationOutcome>(payload)),
            "failed" => new Failed(ParseEnum<DictationFailure>(payload)),
            _ => throw new InvalidDataException($"Unknown state {name}"),
        };
    }

    private static DictationEvent ParseEvent(string name)
    {
        var (kind, payload) = Split(name);
        return kind switch
        {
            "hotkeyBegin" => new HotkeyBegin(),
            "lockIn" => new LockIn(),
            "finalize" => new StopRecording(),
            "cancel" => new Cancel(),
            "abortAccidental" => new AbortAccidental(),
            "engineStarted" => new EngineStarted(),
            "engineFailed" => new EngineFailed(ParseEnum<DictationFailure>(payload)),
            "audioFinalized" => new AudioFinalized(),
            "noAudioCaptured" => new NoAudioCaptured(),
            "silenceOnly" => new SilenceOnly(),
            "transcriptReady" => new TranscriptReady(),
            "transcriptFailed" => new TranscriptFailed(ParseEnum<DictationFailure>(payload)),
            "queuedForRetry" => new DictationEvent.QueuedForRetry(),
            "inserted" => new DictationEvent.Inserted(),
            "insertionFellBackToClipboard" => new InsertionFellBackToClipboard(),
            "frontmostChangedAwaitingChip" => new FrontmostChangedAwaitingChip(),
            "insertionBlockedSecure" => new InsertionBlockedSecure(),
            _ => throw new InvalidDataException($"Unknown event {name}"),
        };
    }

    private static (string Kind, string? Payload) Split(string name)
    {
        var colon = name.IndexOf(':', StringComparison.Ordinal);
        return colon < 0 ? (name, null) : (name[..colon], name[(colon + 1)..]);
    }

    private static T ParseEnum<T>(string? camelName) where T : struct, Enum =>
        Enum.Parse<T>(camelName ?? throw new InvalidDataException("Missing payload"), ignoreCase: true);
}
