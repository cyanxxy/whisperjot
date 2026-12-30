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

namespace WhisperJot.Platform.Windows;

public sealed class LifetimeTests
{
    // WASAPI IAudioClient.GetService and .NET ComObject.FinalRelease,
    // reviewed 2026-12-26. Track explicit ownership of each returned
    // object and the raw reference separately. No COM pointer is created.
    private enum Step { Enumerator, Device, Client, Initialize, Event, Register, Raw, Capture, Start, Stop, None }

    private sealed class Script(Step fail, int code)
    {
        internal bool Abandoned { get; init; }
        internal readonly List<Step> Calls = [];
        internal readonly HashSet<Step> Live = [];
        internal readonly List<Step> Freed = [];
        internal readonly List<string> Errors = [];

        internal void Visit(Step at)
        {
            Calls.Add(at);
            if (at == fail) { throw new ScriptedError(code); }
        }

        internal Claim Acquire(Step at)
        {
            Visit(at);
            if (!Live.Add(at)) { Errors.Add($"duplicate {at}"); }
            return new Claim(this, at);
        }

        internal Handle CreateEvent()
        {
            if (fail != Step.Event) { return new Handle(Acquire(Step.Event)); }
            Calls.Add(Step.Event);
            return Handle.Null;
        }
    }

    private sealed class ScriptedError : Exception
    {
        internal ScriptedError(int code) => HResult = code;
    }

    private sealed class Claim(Script script, Step name)
    {
        internal void Start() => script.Visit(Step.Start);
        internal void Stop() => script.Visit(Step.Stop);
        internal void FinalRelease()
        {
            if (!script.Live.Remove(name)) { script.Errors.Add($"double release {name}"); }
            if (name == Step.Client && script.Live.Contains(Step.Capture)) { script.Errors.Add("client freed first"); }
            script.Freed.Add(name);
        }
    }

    private readonly record struct Handle(Claim? Event)
    {
        internal static Handle Null => default;
        internal bool IsNull => Event is null;
        internal void Close() => Event!.FinalRelease();
    }

    private const int ElementNotFound = unchecked((int)0x80070490);

    /* stream */

    [Fact]
    public void Cancellation_during_setup_releases_every_resource_without_starting()
    {
        var script = new Script(Step.None, -1) { Abandoned = true };
        Assert.Throws<AudioCaptureException>(() => Stream.Open(script));
        Assert.DoesNotContain(Step.Start, script.Calls);
        Assert.Empty(script.Live);
        Assert.Empty(script.Errors);
        Assert.Equal(6, script.Freed.Count);
    }

    [Fact]
    public void Every_open_failure_and_normal_dispose_release_each_owned_resource_once()
    {
        foreach (var step in Enum.GetValues<Step>())
        foreach (var code in new[] { -1, -2, ElementNotFound })
        {
            var script = new Script(step, code);
            if (step < Step.Stop)
            {
                var error = Assert.Throws<AudioCaptureException>(() => Stream.Open(script));
                var expected = step == Step.Event ? AudioCaptureError.EngineFailed : code switch
                {
                    -2 => AudioCaptureError.AccessDenied,
                    ElementNotFound => AudioCaptureError.NoMicrophone,
                    _ => AudioCaptureError.EngineFailed,
                };
                Assert.Equal(expected, error.Error);
            }
            else
            {
                using var stream = Stream.Open(script);
                Assert.Equal(new[] { Step.Client, Step.Event, Step.Capture }, script.Live.Order());
            }
            Assert.Equal(Enum.GetValues<Step>().Where(s => s <= step && s < Step.None), script.Calls);
            Assert.Empty(script.Errors);
            Assert.Empty(script.Live);
            Step[] owned = [Step.Enumerator, Step.Device, Step.Client, Step.Event, Step.Raw, Step.Capture];
            Assert.Equal(owned.Where(s => s < step), script.Freed.Order());
        }
    }
}
