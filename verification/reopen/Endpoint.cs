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

using System.Buffers;
using System.Diagnostics.CodeAnalysis;
using System.Runtime.InteropServices;
using System.Threading.Channels;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Audio;
using WhisperJot.Core.Storage;

namespace WhisperJot.Platform.Windows;

public sealed partial class WasapiCapture : IAudioCapture
{
    // Use distinct test codes for WASAPI error names. No ABI assumptions.
    // Microsoft IAudioCaptureClient.GetBuffer and Recovering from an
    // Invalid-Device Error, reviewed 2026-12-26.
    private readonly record struct HRESULT(int Value)
    {
        public static HRESULT AUDCLNT_E_DEVICE_INVALIDATED => new(1);
        public static HRESULT AUDCLNT_E_RESOURCES_INVALIDATED => new(2);
        public static HRESULT AUDCLNT_E_SERVICE_NOT_RUNNING => new(3);
        public static HRESULT E_ACCESSDENIED => new(-2);
    }

    private enum Flags : uint { AUDCLNT_BUFFERFLAGS_DATA_DISCONTINUITY = 1, AUDCLNT_BUFFERFLAGS_SILENT = 2 }
    private sealed class Failure : Exception
    {
        internal Failure(int code) => HResult = code;
    }

    internal readonly record struct Tick(int Delay = 100, int Loss = 0, int Frames = 0, short Value = 0, bool Stop = false);

    internal sealed class Rig
    {
        internal readonly FakeTimeProvider Clock = new();
        internal readonly FakeTimeProvider StartClock = new();
        internal readonly Queue<int> Opens = new();
        internal readonly Queue<Tick> Ticks = new();
        internal readonly List<long> Attempts = [];
        internal readonly List<int> Delays = [];
        internal readonly List<string> Changes = [];
        internal readonly List<string> Deaths = [];
        internal readonly List<string> Edges = [];
        internal readonly WasapiCapture Capture;
        internal Action<string>? At;
        internal int Active, Acquired, Released, Reads, Closed;
        internal int Rented, Returned;
        internal int? GoodWritesLeft;
        private readonly long _origin;

        internal Rig()
        {
            _origin = Clock.GetTimestamp();
            Capture = new WasapiCapture(NullLogger.Instance, Clock) { Endpoint = this };
            Capture.DeviceChanged += (_, e) => Changes.Add(e.Message);
            Capture.EngineDied += (_, e) => Deaths.Add(e.Message);
        }

        internal long Elapsed => (long)Clock.GetElapsedTime(_origin).TotalMilliseconds;
        internal short[] Rent(int frames)
        {
            Rented++;
            return ArrayPool<short>.Shared.Rent(frames);
        }

        internal void Return(short[] samples)
        {
            ArrayPool<short>.Shared.Return(samples);
            Interlocked.Increment(ref Returned);
        }

        internal void BeforeWrite()
        {
            if (GoodWritesLeft is null) { return; }
            if (GoodWritesLeft == 0) { throw new IOException("scripted refusal"); }
            GoodWritesLeft--;
        }

        internal void Edge(string name)
        {
            Edges.Add(name);
            At?.Invoke(name);
        }

        internal Device Open()
        {
            Edge("open");
            Attempts.Add(Elapsed);
            int next = Opens.Dequeue();
            if (next != 0)
            {
                throw Classify(new Failure(next));
            }
            if (Active != 0) { throw new InvalidOperationException("overlapping streams"); }
            Edge("activate");
            Active++;
            Acquired++;
            return new Device(this);
        }

        // .NET 10 FakeTimeProvider and Task.WaitAsync, reviewed 2026-12-26.
        // Leave the actual WhenAny in TryReopen. Only advance a scheduled timer.
        internal Task WaitForRetry(Task delay, TimeSpan wait)
        {
            Delays.Add((int)wait.TotalMilliseconds);
            Edge("backoff");
            if (!Capture._stopSignal.Task.IsCompleted) { Clock.Advance(wait); }
            return delay;
        }

        internal void RequestStop()
        {
            Capture._stopRequested = true;
            Capture._stopSignal.TrySetResult();
        }
    }

    internal sealed class Device(Rig rig) : IDisposable
    {
        private Tick _tick;
        private bool _ready;
        internal Device Capture => this;

        internal void Wait(uint milliseconds)
        {
            if (milliseconds != 100 || !rig.Ticks.TryDequeue(out _tick))
            {
                throw new InvalidOperationException("unscripted wait");
            }
            rig.Edge("wait");
            rig.Clock.Advance(TimeSpan.FromMilliseconds(_tick.Delay));
            if (_tick.Stop) { rig.RequestStop(); }
            _ready = true;
        }

        internal void GetNextPacketSize(out uint frames)
        {
            if (_ready && _tick.Loss != 0) { throw new Failure(_tick.Loss); }
            frames = _ready ? (uint)_tick.Frames : 0;
        }

        internal short[] GetBuffer(out uint available, out uint flags)
        {
            rig.Edge("read");
            rig.Reads++;
            available = (uint)_tick.Frames;
            flags = 0;
            return Enumerable.Repeat(_tick.Value, _tick.Frames).ToArray();
        }

        internal void ReleaseBuffer(uint available)
        {
            _ready = false;
            rig.Released++;
        }

        public void Dispose()
        {
            rig.Active--;
            rig.Closed++;
            rig.Edge("close");
        }
    }

    private Rig Endpoint { get; set; } = null!;
    internal Action Dispatch { get; private set; } = null!;
    internal bool Ended => _captureEnded.Task.IsCompleted;
    internal bool Stopping => _stopRequested;
    internal bool Abandoned => OpenAbandoned;
    internal Task Drain => _writerTask ?? Task.CompletedTask;

    internal Task RunLoop()
    {
        CaptureLoop();
        return _opened.Task;
    }

    /* binding */
