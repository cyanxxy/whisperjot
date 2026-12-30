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
using System.Runtime.InteropServices.Marshalling;
using System.Threading.Channels;
using Microsoft.Extensions.Logging;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.Media.Audio;
using Windows.Win32.System.Com;
using WhisperJot.Core.Audio;
using WhisperJot.Core.Storage;

namespace WhisperJot.Platform.Windows;

/// <summary>
/// Microphone capture through WASAPI, written straight to the session's PCM
/// master. The engine converts whatever the device produces to 16 kHz mono
/// 16-bit for us (<c>AUTOCONVERTPCM</c>), so there is no resampler here.
/// </summary>
/// <remarks>
/// Two threads, so a slow disk can never make the device drop audio. A
/// high-priority capture thread only copies packets out of the device buffer
/// into a channel; a writer task appends them to the file, meters them and
/// hands them to the optional sink, in that order, so audio is on disk before
/// any of it goes anywhere else. One instance records one session.
/// </remarks>
[SuppressMessage("Design", "CA1001:Types that own disposable fields should be disposable",
    Justification = "IAudioCapture.StopAsync is the single release point: it closes the file and the device.")]
public sealed partial class WasapiCapture : IAudioCapture
{
    /// <summary>The level meter's rate (about 10 Hz), which the coordinator's noise thresholds were calibrated at.</summary>
    private const int LevelWindowFrames = FileLayout.SampleRate / 10;

    /// <summary>A device that keeps vanishing must not hold a session in a rebuild loop.</summary>
    private const int MaxRebuilds = 3;

    /// <summary>
    /// Waits before each attempt to reopen a lost microphone. Windows promotes
    /// the next default device a moment after the old one goes, so an
    /// immediate reopen found nothing and ended a recording that a short wait
    /// would have kept. The audio in between is a gap either way (marked).
    /// </summary>
    private static readonly TimeSpan[] ReopenBackoff =
        [TimeSpan.Zero, TimeSpan.FromMilliseconds(150), TimeSpan.FromMilliseconds(400), TimeSpan.FromMilliseconds(1000)];

    /// <summary>Disk writes failing this many times in a row is a disk problem, not a hiccup (F22).</summary>
    private const int MaxConsecutiveWriteFailures = 3;

    /// <summary>
    /// A running stream delivers every 10 ms or so. This long without a packet
    /// and it is dead without having said so: a headset that dropped its link.
    /// </summary>
    private static readonly TimeSpan StallAfter = TimeSpan.FromSeconds(2);

    private const uint WaitTimeoutMilliseconds = 100;
    private const int StartTimeoutMilliseconds = 5_000;

    /// <summary>
    /// How long a stop waits for the capture thread. Draining the tail takes
    /// one wait (100 ms); a thread still stuck past this is inside a WASAPI
    /// call that has not returned (a device that hung while opening), and the
    /// session must not wait on it forever: what reached the file is the recording.
    /// </summary>
    private static readonly TimeSpan StopDeadline = TimeSpan.FromSeconds(3);

    /// <summary>HRESULT_FROM_WIN32(ERROR_NOT_FOUND): no capture endpoint exists at all.</summary>
    private const int ElementNotFound = unchecked((int)0x80070490);

    private static readonly StrategyBasedComWrappers ComWrappers = new();

    private readonly ILogger _log;
    private readonly Channel<Packet> _packets = Channel.CreateUnbounded<Packet>(
        new UnboundedChannelOptions { SingleReader = true });

    private readonly TaskCompletionSource _opened = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly TaskCompletionSource _captureEnded = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private Thread? _captureThread;
    private Task? _writerTask;
    private PcmFileWriter? _writer;
    private Action<ReadOnlyMemory<byte>>? _sink;
    private volatile bool _stopRequested;

    /// <summary>Packets the device marked as following a gap. Capture thread only.</summary>
    private int _discontinuities;
    private int _stopped;

    // Owned by the writer until StopAsync drains it.
    private readonly List<double> _gapMarkers = [];
    private bool _lostOpeningAudio;
    private long _levelFrames;
    private double _levelSumSquares;
    private float _peakLevel;
    private bool _metered;

    /// <summary>Completed by a stop, so a reopen backoff in progress ends at once.</summary>
    private readonly TaskCompletionSource _stopSignal = new(TaskCreationOptions.RunContinuationsAsynchronously);

    private readonly TimeProvider _time;

    /// <summary>Creates a capture for one session.</summary>
    public WasapiCapture(ILogger logger, TimeProvider time)
    {
        _log = logger;
        _time = time;
    }

    /// <inheritdoc/>
    public event EventHandler<AudioLevelEventArgs>? LevelChanged;

    /// <inheritdoc/>
    public event EventHandler<AudioCaptureMessageEventArgs>? DeviceChanged;

    /// <inheritdoc/>
    public event EventHandler? WriteFailed;

    /// <inheritdoc/>
    public event EventHandler<AudioCaptureMessageEventArgs>? EngineDied;

    /// <inheritdoc/>
    public async Task StartAsync(string pcmPath, Action<ReadOnlyMemory<byte>>? pcmSink = null, CancellationToken cancellationToken = default)
    {
        if (_captureThread is not null || _stopRequested)
        {
            throw new InvalidOperationException("A capture records one session.");
        }
        cancellationToken.ThrowIfCancellationRequested();
        try
        {
            _writer = new PcmFileWriter(pcmPath);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            throw new AudioCaptureException(AudioCaptureError.Storage, "The recording file could not be created.", e);
        }
        _sink = pcmSink;
        _writerTask = Task.Run(WriteLoopAsync, CancellationToken.None); // the audio writer outlives a cancelled start

        // Resolve a single race on the worker or cancellation thread. Waiting
        // for the owner to resume after a timeout could let a late open start
        // recording (Microsoft Learn, CancellationToken.Register and
        // TaskCompletionSource.TrySetCanceled, checked 2026-12-30).
        using var timeout = new CancellationTokenSource(TimeSpan.FromMilliseconds(StartTimeoutMilliseconds), _time);
        using var deadline = timeout.Token.Register(() => _opened.TrySetException(
            new AudioCaptureException(AudioCaptureError.EngineFailed, "The microphone did not start in time.")));
        using var cancellation = cancellationToken.Register(() => _opened.TrySetCanceled(cancellationToken));
        _captureThread = new Thread(CaptureLoop)
        {
            IsBackground = true,
            Name = "WhisperJot audio capture",
            Priority = ThreadPriority.Highest,
        };
        _captureThread.Start();
        await _opened.Task;
    }

    private bool OpenAbandoned => _stopRequested || _opened.Task.IsCanceled || _opened.Task.IsFaulted;

    /// <inheritdoc/>
    public async Task<AudioCaptureResult> StopAsync()
    {
        if (Interlocked.Exchange(ref _stopped, 1) == 1)
        {
            throw new InvalidOperationException("StopAsync may be called once.");
        }
        _stopRequested = true;
        _stopSignal.TrySetResult();
        _opened.TrySetCanceled();
        var missedDeadline = false;
        if (_captureThread is not null)
        {
            try
            {
                await _captureEnded.Task.WaitAsync(StopDeadline, _time); // the capture thread drains the device's tail first
            }
            catch (TimeoutException)
            {
                // Left behind, it ends when the call it is stuck in returns; the
                // packets it might still produce find the channel closed.
                missedDeadline = true;
                Log.CaptureThreadStuck(_log);
            }
        }
        _packets.Writer.TryComplete();
        if (_writerTask is not null)
        {
            await _writerTask;
        }
        var writer = _writer;
        if (writer is null)
        {
            return new AudioCaptureResult(0, TimeSpan.Zero, []);
        }
        try
        {
            writer.Dispose();
        }
        catch (IOException e)
        {
            // The data is in the page cache; only the final flush to the device failed.
            Log.CloseFailed(_log, e);
        }
        if (missedDeadline)
        {
            // The writer drained everything admitted before channel closure.
            // The device may still hold the end of the last word.
            MarkGap(writer.FramesWritten);
        }
        return new AudioCaptureResult(
            writer.FramesWritten,
            writer.Duration,
            _gapMarkers,
            PeakLevel: _metered ? _peakLevel : 1.0f,
            PeakIsTrustworthy: _metered)
        {
            LostOpeningAudio = _lostOpeningAudio,
        };
    }

    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "The capture thread's top level: any failure ends the recording and is reported as EngineDied with the audio kept.")]
    private void CaptureLoop()
    {
        var com = PInvoke.CoInitializeEx(COINIT.COINIT_MULTITHREADED);
        uint taskIndex = 0;
        using var priority = PInvoke.AvSetMmThreadCharacteristics("Audio", ref taskIndex);
        var rebuilds = 0;
        Stream? stream = null;
        try
        {
            if (OpenAbandoned)
            {
                return;
            }
            try
            {
                stream = Stream.Open(this);
            }
            catch (AudioCaptureException e)
            {
                _opened.TrySetException(e);
                return;
            }
            if (!_opened.TrySetResult() || _stopRequested)
            {
                return; // stopped while opening: dispose without pumping
            }

            while (true)
            {
                var stalled = false;
                try
                {
                    if (Pump(stream))
                    {
                        return; // stop requested and the tail drained
                    }
                    stalled = true;
                    Log.Stalled(_log, StallAfter.TotalSeconds);
                }
                catch (Exception e) when (IsStreamLost(e.HResult))
                {
                    // The mic was unplugged, the stream was suspended, or
                    // the audio service restarted.
                }
                // Mark the seam and carry on with whatever is the default now.
                stream.Dispose();
                stream = null;
                QueueGap();
                if (_stopRequested || ++rebuilds > MaxRebuilds || !TryReopen(out stream))
                {
                    if (_stopRequested)
                    {
                        return;
                    }
                    Log.EngineGaveUp(_log, rebuilds);
                    EngineDied?.Invoke(this, new AudioCaptureMessageEventArgs(
                        stalled ? "The microphone stopped sending sound" : "The microphone was disconnected"));
                    return;
                }
                if (_stopRequested)
                {
                    return;
                }
                DeviceChanged?.Invoke(this, new AudioCaptureMessageEventArgs(
                    stalled ? "Microphone restarted — still recording" : "Microphone changed — still recording"));
            }
        }
        catch (Exception e)
        {
            Log.CaptureFailed(_log, e);
            QueueGap();
            EngineDied?.Invoke(this, new AudioCaptureMessageEventArgs("The microphone stopped working"));
        }
        finally
        {
            try
            {
                stream?.Dispose();
                if (_discontinuities > 0)
                {
                    Log.Discontinuities(_log, _discontinuities);
                }
                if (com.Succeeded)
                {
                    PInvoke.CoUninitialize();
                }
            }
            finally
            {
                // Whatever the teardown did, a stop must not wait on this thread.
                _captureEnded.TrySetResult();
            }
        }
    }

    /// <summary>
    /// The stream is gone but a new one may open: the errors
    /// IAudioCaptureClient::GetBuffer documents for a device that went away,
    /// a stream whose resources were invalidated ("the stream is suspended"),
    /// and an audio service that is not running (learn.microsoft.com, checked
    /// 2026-11-16). "Recovering from an Invalid-Device Error" prescribes the
    /// same cure for all of them: release the client and open the default again.
    /// </summary>
    private static bool IsStreamLost(int hResult) =>
        hResult == HRESULT.AUDCLNT_E_DEVICE_INVALIDATED.Value
        || hResult == HRESULT.AUDCLNT_E_RESOURCES_INVALIDATED.Value
        || hResult == HRESULT.AUDCLNT_E_SERVICE_NOT_RUNNING.Value;

    private bool TryReopen([NotNullWhen(true)] out Stream? stream)
    {
        foreach (var wait in ReopenBackoff)
        {
            if (wait > TimeSpan.Zero)
            {
                // Blocking is fine on the capture thread's own; a stop ends the wait.
                Task.WhenAny(Task.Delay(wait, _time), _stopSignal.Task).GetAwaiter().GetResult();
            }
            if (_stopRequested)
            {
                break;
            }
            try
            {
                stream = Stream.Open(this);
                return true;
            }
            catch (AudioCaptureException e)
            {
                Log.ReopenFailed(_log, e);
            }
        }
        stream = null;
        return false;
    }

    /// <summary>Copies packets out of the device buffer until a stop is requested, then drains what is left.</summary>
    /// <returns>False when the stream has stopped delivering (<see cref="StallAfter"/>).</returns>
    private unsafe bool Pump(Stream stream)
    {
        var firstPacket = true;
        var lastPacket = _time.GetTimestamp();
        while (true)
        {
            var stopping = _stopRequested;
            PInvoke.WaitForSingleObject(stream.Event, WaitTimeoutMilliseconds);
            stream.Capture.GetNextPacketSize(out var frames);
            if (frames > 0)
            {
                lastPacket = _time.GetTimestamp();
            }
            while (frames > 0)
            {
                byte* data;
                stream.Capture.GetBuffer(&data, out var available, out var flags, null, null);
                var samples = ArrayPool<short>.Shared.Rent((int)available);
                var span = samples.AsSpan(0, (int)available);
                if ((flags & (uint)_AUDCLNT_BUFFERFLAGS.AUDCLNT_BUFFERFLAGS_DATA_DISCONTINUITY) != 0 && !firstPacket)
                {
                    // Stream startup is a state transition. Only subsequent
                    // glitches are gaps (Microsoft Learn, GetBuffer and
                    // _AUDCLNT_BUFFERFLAGS, checked 2026-12-30).
                    _discontinuities++;
                    QueueGap();
                }
                firstPacket = false;
                if ((flags & (uint)_AUDCLNT_BUFFERFLAGS.AUDCLNT_BUFFERFLAGS_SILENT) != 0)
                {
                    span.Clear();
                }
                else
                {
                    new ReadOnlySpan<short>(data, (int)available).CopyTo(span);
                }
                var accepted = _packets.Writer.TryWrite(new Packet(samples, (int)available));
                if (!accepted)
                {
                    ArrayPool<short>.Shared.Return(samples);
                }
                stream.Capture.ReleaseBuffer(available);
                if (!accepted)
                {
                    return true; // the stop deadline closed the channel
                }
                stream.Capture.GetNextPacketSize(out frames);
            }
            // The stop flag is read before the last wait, so the packet in flight
            // when the key went up is drained rather than discarded.
            if (stopping)
            {
                return true;
            }
            if (_time.GetElapsedTime(lastPacket) >= StallAfter)
            {
                // A slow GetBuffer can outlast the stall clock while stop is
                // waiting. The drain just reached an empty device queue.
                return _stopRequested;
            }
        }
    }

    // Queue the seam behind all pre-restart packets. Only the writer knows
    // how many of those packets reached disk, including any refused writes.
    private void QueueGap() => _packets.Writer.TryWrite(default);

    private void MarkGap(long frames)
    {
        var at = (double)frames / FileLayout.SampleRate;
        if (_gapMarkers.Count == 0 || _gapMarkers[^1] != at)
        {
            _gapMarkers.Add(at);
        }
    }

    private async Task WriteLoopAsync()
    {
        var writer = _writer ?? throw new InvalidOperationException("The recording file has not been opened.");
        var consecutiveFailures = 0;
        var writeFailedRaised = false;
        await foreach (var packet in _packets.Reader.ReadAllAsync())
        {
            if (packet.Samples is null)
            {
                MarkGap(writer.FramesWritten);
                continue;
            }
            try
            {
                var samples = packet.Samples.AsSpan(0, packet.Count);
                if (writeFailedRaised)
                {
                    continue;
                }
                try
                {
                    writer.Write(samples);
                    consecutiveFailures = 0;
                }
                catch (Exception e) when (e is IOException or UnauthorizedAccessException)
                {
                    MarkGap(writer.FramesWritten);
                    _lostOpeningAudio |= writer.FramesWritten == 0;
                    Log.WriteFailed(_log, e);
                    if (!writer.CanContinue || ++consecutiveFailures >= MaxConsecutiveWriteFailures)
                    {
                        writeFailedRaised = true;
                        WriteFailed?.Invoke(this, EventArgs.Empty);
                    }
                    continue; // never send audio onward that is not on disk
                }
                Meter(samples);
                if (_sink is { } sink)
                {
                    sink(MemoryMarshal.AsBytes(samples).ToArray());
                }
            }
            finally
            {
                ArrayPool<short>.Shared.Return(packet.Samples);
            }
        }
    }

    private void Meter(ReadOnlySpan<short> samples)
    {
        foreach (var sample in samples)
        {
            double normalized = sample / 32768.0;
            _levelSumSquares += normalized * normalized;
            if (++_levelFrames < LevelWindowFrames)
            {
                continue;
            }
            var level = AudioLevelCurve.LevelFromRms((float)Math.Sqrt(_levelSumSquares / _levelFrames));
            _peakLevel = Math.Max(_peakLevel, level);
            _metered = true;
            _levelFrames = 0;
            _levelSumSquares = 0;
            LevelChanged?.Invoke(this, new AudioLevelEventArgs(level));
        }
    }

    private readonly record struct Packet(short[]? Samples, int Count);

    /// <summary>One open WASAPI capture stream on the default input device.</summary>
    private sealed unsafe class Stream : IDisposable
    {
        private readonly IAudioClient _client;

        private Stream(IAudioClient client, IAudioCaptureClient capture, HANDLE @event)
        {
            _client = client;
            Capture = capture;
            Event = @event;
        }

        public IAudioCaptureClient Capture { get; }

        public HANDLE Event { get; }

        /// <summary>Opens and starts the default capture device in 16 kHz mono 16-bit, shared and event-driven.</summary>
        public static Stream Open(WasapiCapture owner)
        {
            IMMDeviceEnumerator? enumerator = null;
            IMMDevice? device = null;
            IAudioClient? client = null;
            IAudioCaptureClient? capture = null;
            var @event = HANDLE.Null;
            try
            {
                enumerator = MMDeviceEnumerator.CreateInstance<IMMDeviceEnumerator>();
                // eConsole is the microphone the user picked in Sound settings,
                // and the role documented for "voice commands"; eCommunications
                // is the separate default for "talking to another person"
                // (ERole, learn.microsoft.com, as of 2026-10-30), which Windows
                // hands to a headset on its own — it recorded a desk-mic user
                // from the headset instead. The Mac takes the default input
                // device (kAudioHardwarePropertyDefaultInputDevice); this is it.
                enumerator.GetDefaultAudioEndpoint(EDataFlow.eCapture, ERole.eConsole, out device);
                var clientId = typeof(IAudioClient).GUID;
                device.Activate(&clientId, CLSCTX.CLSCTX_ALL, null, out var activated);
                client = (IAudioClient)activated;

                var format = new WAVEFORMATEX
                {
                    wFormatTag = (ushort)PInvoke.WAVE_FORMAT_PCM,
                    nChannels = 1,
                    nSamplesPerSec = FileLayout.SampleRate,
                    wBitsPerSample = 16,
                    nBlockAlign = 2,
                    nAvgBytesPerSec = FileLayout.PcmBytesPerSecond,
                };
                // Shared and event-driven: both durations must be 0 (Microsoft
                // Learn, IAudioClient::Initialize remarks, checked 2026-12-30).
                client.Initialize(
                    AUDCLNT_SHAREMODE.AUDCLNT_SHAREMODE_SHARED,
                    PInvoke.AUDCLNT_STREAMFLAGS_EVENTCALLBACK
                        | PInvoke.AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM
                        | PInvoke.AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
                    0, 0, &format, null);

                @event = PInvoke.CreateEvent((global::Windows.Win32.Security.SECURITY_ATTRIBUTES*)null, false, false, default(PCWSTR));
                if (@event.IsNull)
                {
                    throw new AudioCaptureException(AudioCaptureError.EngineFailed, "The capture event could not be created.");
                }
                client.SetEventHandle(@event);
                var captureId = typeof(IAudioCaptureClient).GUID;
                client.GetService(&captureId, out var raw);
                try
                {
                    capture = (IAudioCaptureClient)ComWrappers.GetOrCreateObjectForComInstance((nint)raw, CreateObjectFlags.None);
                }
                finally
                {
                    Marshal.Release((nint)raw);
                }
                if (owner.OpenAbandoned)
                {
                    throw new AudioCaptureException(AudioCaptureError.EngineFailed, "Microphone start was cancelled.");
                }
                client.Start();
                return new Stream(client, capture, @event);
            }
            catch (Exception e)
            {
                // Every failure, ours included: a half-built stream holds the
                // device until a GC that may run after this thread left COM.
                if (!@event.IsNull)
                {
                    PInvoke.CloseHandle(@event);
                }
                Release(capture);
                Release(client);
                if (e is AudioCaptureException)
                {
                    throw;
                }
                throw Classify(e);
            }
            finally
            {
                // Only the client is kept; release the rest now rather than at a
                // GC that may run after this thread has left COM.
                Release(device);
                Release(enumerator);
            }
        }

        /// <summary>
        /// Maps a failure to why the mic could not start. COM source generators
        /// raise the .NET exception for an HRESULT (E_ACCESSDENIED becomes
        /// UnauthorizedAccessException), so the HRESULT decides, not the type.
        /// </summary>
        private static AudioCaptureException Classify(Exception e) => e.HResult switch
        {
            ElementNotFound => new AudioCaptureException(AudioCaptureError.NoMicrophone, "No microphone is connected.", e),
            var hr when hr == HRESULT.E_ACCESSDENIED.Value => new AudioCaptureException(
                AudioCaptureError.AccessDenied, "Microphone access is off in Windows privacy settings.", e),
            _ => new AudioCaptureException(AudioCaptureError.EngineFailed, "The microphone could not be opened.", e),
        };

        /// <remarks>
        /// Never throws: it runs on the capture thread, where an escaping
        /// exception would end the process, and a stream that cannot be stopped
        /// is gone with its device anyway.
        /// </remarks>
        [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
            Justification = "A release on the capture thread must not throw; the stream is being abandoned either way.")]
        public void Dispose()
        {
            try
            {
                _client.Stop();
            }
            catch (Exception)
            {
                // Already gone with its device, the stream suspended, or the
                // audio service down: there is nothing left to stop.
            }
            Release(Capture);
            Release(_client);
            PInvoke.CloseHandle(Event);
        }

        /// <summary>Releases a COM object now, on the thread that owns this stream's COM apartment.</summary>
        private static void Release(object? comObject)
        {
            if (comObject is ComObject wrapper)
            {
                wrapper.FinalRelease();
            }
        }
    }

    private static partial class Log
    {
        [LoggerMessage(Level = LogLevel.Error, Message = "Audio capture failed")]
        public static partial void CaptureFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Warning, Message = "Reopening the microphone failed")]
        public static partial void ReopenFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Warning, Message = "No audio for {Seconds:F0}s — restarting the microphone")]
        public static partial void Stalled(ILogger logger, double seconds);

        [LoggerMessage(Level = LogLevel.Error, Message = "Giving up on the microphone after {Rebuilds} rebuilds")]
        public static partial void EngineGaveUp(ILogger logger, int rebuilds);

        [LoggerMessage(Level = LogLevel.Warning, Message = "The microphone reported {Count} gaps in the audio during this recording")]
        public static partial void Discontinuities(ILogger logger, int count);

        [LoggerMessage(Level = LogLevel.Error, Message = "Writing audio to disk failed")]
        public static partial void WriteFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Error, Message = "The capture thread did not finish in time; the recording ends with what reached the disk")]
        public static partial void CaptureThreadStuck(ILogger logger);

        [LoggerMessage(Level = LogLevel.Warning, Message = "Closing the recording failed after its data was written")]
        public static partial void CloseFailed(ILogger logger, Exception exception);
    }
}
