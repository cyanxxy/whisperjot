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

using System.Diagnostics;
using System.Runtime.InteropServices;
using Microsoft.Extensions.Logging;
using WhisperJot.Core.Transcription;
using WhisperJot.Core.Transcription.Gguf;

namespace WhisperJot.Platform.Windows;

/// <summary>What the on-device engine is doing, for Settings.</summary>
/// <param name="Model">The loaded model, or null.</param>
/// <param name="Device">Where it runs.</param>
/// <param name="Note">Why it is not on the GPU, when that was wanted.</param>
public sealed record LocalEngineStatus(string? Model, string? Device, string? Note);

/// <summary>
/// The loaded GGUF model, one at a time, on transcribe.cpp: Vulkan when the
/// PC has a working driver, else the CPU.
/// </summary>
/// <remarks>
/// <para>
/// The Windows half of the macOS app's <c>GGUFRuntime</c>, with Vulkan where
/// that one has Metal, and the same status handling.
/// </para>
/// <para>
/// One run at a time, because the library allows one active run per session.
/// The gate is the C# counterpart of the macOS actor: callers queue on it
/// asynchronously, and the native calls themselves run on the thread pool so
/// no caller's thread is held for the length of a transcription.
/// </para>
/// <para>
/// GPU work goes through <see cref="GpuGuard"/>, because a Vulkan driver
/// crash takes the process with it and cannot be caught. Registering the
/// backends, loading on the GPU and the first run there are all driver code;
/// once one run has succeeded on this device the driver has shown it works,
/// and later runs skip the marker write.
/// </para>
/// </remarks>
public sealed partial class GgufRuntime : ILocalSpeechRuntime, ISpeechDetector, IDisposable
{
    /// <summary>
    /// Speech probability that counts as speech, and the shortest speech that
    /// does. Hex's (<c>speech_detector.rs</c> at ae1cdf7, MIT, read 2026-11-23):
    /// Silero's own 0.5 misses a whisper, and its 250 ms drops a short "Ok".
    /// </summary>
    private const double SpeechThreshold = 0.4;
    private const int MinSpeechMs = 160;

    /// <summary>How long the detector waits for a transcription in progress before it declines to say.</summary>
    private static readonly TimeSpan DetectorPatience = TimeSpan.FromSeconds(2);

    /// <summary>The silence a GPU is timed on: the shortest input a model is given.</summary>
    private const int WarmSamples = 24_000;

    private readonly FileLayoutRoot _root;
    private readonly GpuGuard _guard;
    private readonly GpuHealth _health;
    private readonly Func<GgufDevice> _preference;
    private readonly Func<TimeSpan> _idle;
    private readonly Func<bool> _hasModel;
    private readonly ITimer _idleTimer;
    private readonly ILogger _log;
    private readonly SemaphoreSlim _gate = new(1, 1);

    // Everything below is touched only while _gate is held.
    private bool _backendsReady;
    private bool _gpuAvailable;
    private bool _gpuCrashed;
    private bool _gpuProven;
    /// <summary>The GPU failed during a run: the driver's device is gone for this process, for every model. Says why.</summary>
    private string? _gpuLost;
    /// <summary>The models the GPU could not load or hold this session, and why.</summary>
    private readonly Dictionary<string, string> _cpuOnly = new(StringComparer.Ordinal);
    /// <summary>The backends were started without the GPU, at the user's choice or for the detector alone.</summary>
    private bool _startedCpuOnly;
    /// <summary>The loaded model is on a GPU, and which.</summary>
    private bool _onGpu;
    private string? _gpuName;
    private IntPtr _session;
    private string? _loadedId;
    private GgufDevice _loadedFor;
    private readonly HashSet<string> _timed = new(StringComparer.Ordinal);
    private IntPtr _detectorModel;
    private IntPtr _detector;
    private bool _detectorFailed;
    private LocalEngineStatus _status = new(null, null, null);
    private int _disposed;

    /// <summary>Creates the runtime. Nothing native is touched until the first load.</summary>
    /// <param name="root">The app's data folder: models, and the GPU guard's marker.</param>
    /// <param name="version">This build's version, so an update gets a fresh try at the GPU.</param>
    /// <param name="preference">Where models run, read per load.</param>
    /// <param name="idle">How long an unused model stays loaded; zero keeps it.</param>
    /// <param name="hasModel">Whether any transcription model is on this PC: without one, only the detector can be wanted.</param>
    /// <param name="time">The clock for <paramref name="idle"/>.</param>
    /// <param name="logger">Where log lines go.</param>
    public GgufRuntime(
        FileLayoutRoot root, string version, Func<GgufDevice> preference, Func<TimeSpan> idle, Func<bool> hasModel,
        TimeProvider time, ILogger<GgufRuntime> logger)
    {
        ArgumentNullException.ThrowIfNull(time);
        _root = root;
        _guard = new GpuGuard(root, version);
        _health = new GpuHealth(root, version);
        _preference = preference;
        _idle = idle;
        _hasModel = hasModel;
        _log = logger;
        _idleTimer = time.CreateTimer(_ => GiveBackMemory(), null, Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
    }

    /// <summary>The engine loaded, moved to another device, or gave its memory back. Raised on the thread pool.</summary>
    public event EventHandler? StatusChanged;

    /// <summary>What is loaded, and where.</summary>
    public LocalEngineStatus Status => Volatile.Read(ref _status);

    /// <summary>Whether this build can use a GPU at all: ggml's Vulkan module is beside the app.</summary>
    public static bool HasVulkan => File.Exists(Path.Combine(AppContext.BaseDirectory, "ggml-vulkan.dll"));

    /// <summary>Forgets every GPU that failed or was slow, and loads afresh: the user asked to try again.</summary>
    public async Task RetryGpuAsync(CancellationToken cancellationToken)
    {
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            _health.Clear();
            _guard.Forget();
            _timed.Clear();
            _cpuOnly.Clear();
            _gpuLost = null;
            Unload();
        }
        finally
        {
            _gate.Release();
        }
    }

    /// <summary>Whether this build carries transcribe.dll, beside the executable where the imports look for it.</summary>
    public static bool IsPresent => File.Exists(Path.Combine(AppContext.BaseDirectory, "transcribe.dll"));

    /// <inheritdoc />
    public async Task<ClipRun> TranscribeAsync(
        GgufModel model, float[] samples, IReadOnlyList<string> vocabulary, string? language, TimeSpan budget,
        CancellationToken cancellationToken)
    {
        var asked = Stopwatch.GetTimestamp();
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            // A native run cannot be interrupted halfway, and the gate must stay
            // held until it returns; the token stops the pieces after it.
            return await Task.Run(
                () => Native(() => TranscribeClip(
                    model, samples, vocabulary, language, () => budget - Stopwatch.GetElapsedTime(asked), cancellationToken)),
                CancellationToken.None)
                .ConfigureAwait(false);
        }
        finally
        {
            StartIdleClock();
            _gate.Release();
        }
    }

    /// <inheritdoc />
    /// <remarks>Never faults: a detector that could not load or run says nothing, and the words go on.</remarks>
    public async Task<bool?> ContainsSpeechAsync(float[] samples, CancellationToken cancellationToken)
    {
        if (!IsPresent || !GgufCatalog.IsInstalled(_root, LocalModels.SpeechDetector)
            || !await _gate.WaitAsync(DetectorPatience, cancellationToken).ConfigureAwait(false))
        {
            return null;
        }
        try
        {
            return await Task.Run(() => Native(() => ContainsSpeech(samples)), CancellationToken.None).ConfigureAwait(false);
        }
        catch (TranscriptionException e)
        {
            Log.DetectorFailed(_log, e.Detail ?? e.Message);
            return null;
        }
        finally
        {
            _gate.Release();
        }
    }

    /// <summary>
    /// Loads <paramref name="model"/> without running it, so the first
    /// dictation does not pay for the load. Failures are logged, not thrown:
    /// the dictation that follows reports them properly.
    /// </summary>
    /// <remarks>Never faults, so it may be fired and forgotten.</remarks>
    /// <param name="model">The model.</param>
    /// <param name="wanted">Asked once it is this one's turn: the user may have moved on to another while one loaded.</param>
    /// <param name="cancellationToken">Cancels the wait.</param>
    public async Task PrewarmAsync(GgufModel model, Func<bool> wanted, CancellationToken cancellationToken)
    {
        try
        {
            await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        }
        catch (Exception e) when (e is ObjectDisposedException or OperationCanceledException)
        {
            return; // shutting down: nothing to warm for
        }
        try
        {
            if (wanted())
            {
                await Task.Run(() => Native(() => Loaded(model)), CancellationToken.None).ConfigureAwait(false);
            }
        }
        catch (TranscriptionException e)
        {
            Log.PrewarmFailed(_log, model.Id, e.Detail ?? e.Message);
        }
        finally
        {
            StartIdleClock();
            _gate.Release();
        }
    }

    /// <summary>Frees <paramref name="model"/> if it is the one loaded, so its file can be deleted.</summary>
    public async Task UnloadAsync(GgufModel model, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(model);
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            if (_loadedId == model.Id)
            {
                Unload();
            }
        }
        finally
        {
            _gate.Release();
        }
    }

    /// <summary>Frees the model. Called at exit, after the last dictation.</summary>
    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) == 1)
        {
            return;
        }
        _idleTimer.Dispose();
        // Waits for a run in progress: freeing the session under it would
        // crash the process at the moment it is trying to save its state.
        _gate.Wait();
        Unload();
        UnloadDetector();
        _gate.Dispose();
    }

    /// <summary>The time a model stays loaded changed: it counts from now.</summary>
    public void IdleChanged() => StartIdleClock();

    private void StartIdleClock()
    {
        var idle = _idle();
        if (Volatile.Read(ref _disposed) == 0)
        {
            _idleTimer.Change(idle > TimeSpan.Zero ? idle : Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
        }
    }

    /// <summary>Frees a model nobody has used for a while. A busy runtime is checked again later.</summary>
    private void GiveBackMemory()
    {
        try
        {
            if (!_gate.Wait(TimeSpan.Zero))
            {
                // A detector or an unrelated removal may hold the gate without
                // starting another run. ITimer.Change is one-shot here (.NET 10,
                // checked 2026-12-30), so this callback must arrange the next one.
                StartIdleClock();
                return;
            }
        }
        catch (ObjectDisposedException)
        {
            return; // shutting down
        }
        try
        {
            if (_idle() > TimeSpan.Zero)
            {
                Unload();
            }
        }
        finally
        {
            _gate.Release();
        }
    }

    /// <summary>
    /// Runs native work, turning a missing or mismatched transcribe.dll into
    /// the LocalModel failure the rest of the app knows how to present.
    /// </summary>
    private static T Native<T>(Func<T> work)
    {
        try
        {
            return work();
        }
        catch (DllNotFoundException e)
        {
            throw Failure("the on-device runtime (transcribe.dll) is not in this build", e);
        }
        catch (EntryPointNotFoundException e)
        {
            throw Failure("transcribe.dll is not the version this build was made for", e);
        }
    }

    /// <summary>
    /// The families that take any length get the clip whole; the others get
    /// pieces (<see cref="LongClip"/>). The model's own ceiling is not asked:
    /// of the families offered, the ones that enforce one take over an hour,
    /// or have a shorter window here already.
    /// </summary>
    private ClipRun TranscribeClip(
        GgufModel model, float[] samples, IReadOnlyList<string> vocabulary, string? language, Func<TimeSpan> timeLeft,
        CancellationToken cancellationToken)
    {
        var spent = TimeSpan.Zero;
        long decoded = 0;
        return LongClip.Transcribe(
            samples,
            LongClip.WindowSamples(model.Architecture, reportedMilliseconds: 0),
            run: piece =>
            {
                cancellationToken.ThrowIfCancellationRequested();
                if (Volatile.Read(ref _disposed) == 1)
                {
                    throw new OperationCanceledException("The app is closing.");
                }
                var started = Stopwatch.GetTimestamp();
                try
                {
                    return Transcribe(model, piece, vocabulary, language);
                }
                finally
                {
                    spent += Stopwatch.GetElapsedTime(started);
                    decoded += piece.Length;
                }
            },
            // At this clip's own pace so far, with half as much again to spare.
            canAfford: remaining => decoded > 0 && spent * (1.5 * remaining / decoded) < timeLeft());
    }

    private ClipRun Transcribe(GgufModel model, float[] samples, IReadOnlyList<string> vocabulary, string? language)
    {
        var session = Loaded(model);
        var status = Run(session, samples, vocabulary, language, out var text);
        if (status == GgufTranscribeNative.ErrUnsupportedLanguage && language is not null)
        {
            // An import may not have the language it says; it is better heard than refused.
            language = null;
            status = Run(session, samples, vocabulary, language, out text);
        }
        if (status is GgufTranscribeNative.ErrBackend or GgufTranscribeNative.ErrOutOfMemory && _onGpu)
        {
            // Documented as recoverable in-process: free the session and
            // model, reload on the CPU, run again. Slow beats losing the words.
            Log.GpuRunFailed(_log, model.Id, GgufTranscribeNative.Describe(status));
            var failed = status;
            var device = _gpuName;
            Unload();
            var reason = $"The GPU failed while transcribing ({GgufTranscribeNative.Describe(failed)}), so";
            if (failed == GgufTranscribeNative.ErrBackend)
            {
                _gpuLost = $"{reason} models run on the CPU until the app restarts.";
            }
            else
            {
                _cpuOnly[model.Id] = $"{reason} this model runs on the CPU until the app restarts.";
            }
            session = Loaded(model);
            status = Run(session, samples, vocabulary, language, out text);
            // Remembered only once the CPU has shown the recording was not the
            // trouble, and never for memory a game was using at that moment.
            if (status == GgufTranscribeNative.Ok && failed == GgufTranscribeNative.ErrBackend && device is not null)
            {
                _health.RememberFailure(device, GgufTranscribeNative.Describe(failed));
            }
        }

        switch (status)
        {
            case GgufTranscribeNative.Ok:
                return new ClipRun(text, StoppedEarly: false);
            case GgufTranscribeNative.ErrOutputTruncated or GgufTranscribeNative.ErrOutputRepetition
                or GgufTranscribeNative.ErrAborted when text.Length > 0:
                // The decode stopped early, but what it heard is readable;
                // throwing would discard words the model transcribed, and calling
                // it complete would lose the ones it did not reach.
                Log.PartialTranscript(_log, model.Id, GgufTranscribeNative.Describe(status));
                return new ClipRun(text, StoppedEarly: true);
            case GgufTranscribeNative.ErrInputTooShort:
                // Nothing was computed and nothing was said.
                return new ClipRun("", StoppedEarly: false);
            default:
                throw Failure(GgufTranscribeNative.Describe(status));
        }
    }

    /// <summary>One <c>transcribe_run</c>. The text is read only when the status says this run produced it.</summary>
    private unsafe int Run(IntPtr session, float[] samples, IReadOnlyList<string> vocabulary, string? language, out string text)
    {
        var parameters = default(GgufTranscribeNative.RunParams);
        GgufTranscribeNative.RunParamsInit(ref parameters);
        parameters.Timestamps = GgufTranscribeNative.TimestampsNone;

        // The Dictionary goes to the model rather than onto its output where
        // the family can take it (Whisper, Qwen3-ASR, Granite and others per
        // docs/prompting.md at 0.4.1). Parakeet cannot, and the library ignores
        // the terms with a warning, so they are passed anyway: one call shape
        // for every GGUF model, at no cost.
        var terms = new IntPtr[vocabulary.Count];
        var hint = Marshal.StringToCoTaskMemUTF8(language);
        int status;
        try
        {
            parameters.Language = hint;
            for (var i = 0; i < terms.Length; i++)
            {
                terms[i] = Marshal.StringToCoTaskMemUTF8(vocabulary[i]);
            }
            fixed (IntPtr* pointers = terms)
            {
                parameters.Vocabulary = (IntPtr)pointers;
                parameters.VocabularyCount = terms.Length;
                status = Guarded(() => GgufTranscribeNative.Run(session, samples, samples.Length, ref parameters));
            }
        }
        finally
        {
            Marshal.FreeCoTaskMem(hint);
            foreach (var term in terms)
            {
                Marshal.FreeCoTaskMem(term);
            }
        }
        if (status == GgufTranscribeNative.Ok && _onGpu)
        {
            _gpuProven = true;
        }

        // Every status but these leaves the PREVIOUS run's result in place:
        // reading it would hand back the last dictation's words as these.
        text = status is GgufTranscribeNative.Ok or GgufTranscribeNative.ErrOutputTruncated
            or GgufTranscribeNative.ErrOutputRepetition or GgufTranscribeNative.ErrAborted
            ? (GgufTranscribeNative.Text(GgufTranscribeNative.FullText(session)) ?? "").Trim()
            : "";
        return status;
    }

    private IntPtr Loaded(GgufModel model)
    {
        var preference = _preference();
        if (_session != IntPtr.Zero && _loadedId == model.Id && _loadedFor == preference)
        {
            return _session;
        }
        Unload();
        if (_loadedFor != preference)
        {
            _cpuOnly.Clear(); // the user chose again: what did not fit before is theirs to retry
        }
        StartBackends(detectorOnly: false);

        var path = GgufCatalog.FilePath(_root, model);
        var status = GgufTranscribeNative.Ok;
        var session = IntPtr.Zero;
        string? note = null;
        if (Gpu(model, preference, ref note) is { } gpu)
        {
            status = Open(path, gpu.Handle, out session);
            if (status == GgufTranscribeNative.Ok)
            {
                _onGpu = true;
                _gpuName = gpu.Name;
                session = FasterOf(model, path, session, gpu, preference, ref note);
            }
            else
            {
                Log.GpuLoadFailed(_log, model.Id, GgufTranscribeNative.Describe(status));
                note = $"{gpu.Description} could not load this model ({GgufTranscribeNative.Describe(status)}), so it runs on the CPU.";
            }
        }
        if (session == IntPtr.Zero)
        {
            status = Open(path, IntPtr.Zero, out session);
        }
        if (status != GgufTranscribeNative.Ok)
        {
            // The file matched its digest when it was installed, so a load
            // failure usually means it was damaged since; its size alone
            // still says installed, so name the way back.
            throw Failure(
                $"could not load {model.DisplayName} ({GgufTranscribeNative.Describe(status)}). "
                + $"Remove it in Settings › Transcription and {(model.IsImported ? "add" : "download")} it again");
        }
        if (!_onGpu && note is not null)
        {
            // Only now that the CPU has loaded it: a file nothing can load says nothing about the GPU.
            _cpuOnly.TryAdd(model.Id, note);
        }
        _session = session;
        _loadedId = model.Id;
        _loadedFor = preference;
        var backend = GgufTranscribeNative.Text(GgufTranscribeNative.ModelBackend(GgufTranscribeNative.GetModel(session)));
        Log.Loaded(_log, model.Id, backend ?? "an unnamed backend");
        Report(new LocalEngineStatus(model.DisplayName, DeviceOf(session)?.Description ?? backend, note));
        return session;
    }

    /// <summary>
    /// The GPU to load on, or null for the CPU: the first discrete one, else the
    /// first integrated, leaving out under Auto what failed or was slow here.
    /// </summary>
    private GpuDevice? Gpu(GgufModel model, GgufDevice preference, ref string? note)
    {
        if (preference == GgufDevice.Cpu)
        {
            return null;
        }
        note = _gpuLost ?? _cpuOnly.GetValueOrDefault(model.Id);
        if (note is not null)
        {
            return null;
        }
        if (_startedCpuOnly)
        {
            note = "Restart the app to run models on the GPU.";
            return null;
        }
        if (_gpuCrashed)
        {
            note = "The GPU driver crashed the app before, so models run on the CPU. Choose GPU, then restart the app, to try it again.";
            return null;
        }
        if (!_gpuAvailable)
        {
            note = HasVulkan
                ? "No GPU with a working Vulkan driver was found, so models run on the CPU."
                : "This build has no Vulkan support, so models run on the CPU.";
            return null;
        }
        var devices = new List<GpuDevice>();
        for (var i = 0; i < GgufTranscribeNative.DeviceCount(); i++)
        {
            if (Describe(GgufTranscribeNative.DeviceGet(i)) is { } device
                && device.Type is GgufTranscribeNative.DeviceType.Gpu or GgufTranscribeNative.DeviceType.IntegratedGpu)
            {
                devices.Add(device);
            }
        }
        foreach (var device in devices.OrderBy(device => device.Type))
        {
            if (preference == GgufDevice.Gpu || _health.Failure(device.Name, model.Id) is not { } failure)
            {
                return device;
            }
            note = failure.Slow
                ? $"The CPU runs this faster than {device.Description} ({failure.Reason}). Choose GPU to try it again."
                : $"{device.Description} failed before ({failure.Reason}), so models run on the CPU. Choose GPU to try it again.";
        }
        return null;
    }

    /// <summary>
    /// An integrated GPU can be slower than the CPU beside it. Under Auto, one
    /// that takes long over a second and a half of silence is timed against the
    /// CPU, once per model, and the faster of the two is used and remembered.
    /// </summary>
    private IntPtr FasterOf(GgufModel model, string path, IntPtr onGpu, GpuDevice gpu, GgufDevice preference, ref string? note)
    {
        if (preference != GgufDevice.Auto || gpu.Type != GgufTranscribeNative.DeviceType.IntegratedGpu || !_timed.Add(model.Id))
        {
            return onGpu;
        }
        var gpuTime = WarmRun(onGpu);
        if (gpuTime is not { } slow || slow <= GpuHealth.SlowWarmRun)
        {
            return onGpu;
        }
        if (Open(path, IntPtr.Zero, out var onCpu) != GgufTranscribeNative.Ok)
        {
            return onGpu;
        }
        _onGpu = false;
        var cpuTime = WarmRun(onCpu);
        if (cpuTime is not { } fast || fast >= slow)
        {
            GgufTranscribeNative.SessionFree(onCpu);
            _onGpu = true;
            return onGpu;
        }
        GgufTranscribeNative.SessionFree(onGpu);
        _gpuName = null;
        var reason = $"{slow.TotalMilliseconds:0} ms against {fast.TotalMilliseconds:0} ms";
        _health.RememberSlow(gpu.Name, model.Id, reason);
        Log.CpuFaster(_log, model.Id, gpu.Name, reason);
        note = $"The CPU runs this faster than {gpu.Description} ({reason}). Choose GPU to try it again.";
        return onCpu;
    }

    /// <summary>How long a second run over silence takes (the first one compiles shaders); null when it failed.</summary>
    private TimeSpan? WarmRun(IntPtr session)
    {
        var silence = new float[WarmSamples];
        Run(session, silence, [], null, out _);
        var started = Stopwatch.GetTimestamp();
        var status = Run(session, silence, [], null, out _);
        return status is GgufTranscribeNative.Ok or GgufTranscribeNative.ErrOutputRepetition or GgufTranscribeNative.ErrOutputTruncated
            ? Stopwatch.GetElapsedTime(started)
            : null;
    }

    private static GpuDevice? DeviceOf(IntPtr session) =>
        Describe(GgufTranscribeNative.ModelDevice(GgufTranscribeNative.GetModel(session)));

    private static GpuDevice? Describe(IntPtr handle)
    {
        if (handle == IntPtr.Zero)
        {
            return null;
        }
        var info = default(GgufTranscribeNative.DeviceInfo);
        GgufTranscribeNative.DeviceInfoInit(ref info);
        if (GgufTranscribeNative.DeviceGetInfo(handle, ref info) != GgufTranscribeNative.Ok)
        {
            return null;
        }
        var description = GgufTranscribeNative.Text(info.Description) ?? GgufTranscribeNative.Text(info.Name) ?? "this device";
        var name = $"{description} ({GgufTranscribeNative.Text(info.Kind)}, {GgufTranscribeNative.Text(info.DeviceId) ?? "-"})";
        return new GpuDevice(handle, name, description, info.Type);
    }

    /// <summary>A compute device: its handle, the name it is remembered by, and the one shown.</summary>
    private sealed record GpuDevice(IntPtr Handle, string Name, string Description, GgufTranscribeNative.DeviceType Type);

    /// <param name="path">The model's file.</param>
    /// <param name="gpu">The GPU to load on, or zero for the CPU.</param>
    /// <param name="session">The session, on success.</param>
    private int Open(string path, IntPtr gpu, out IntPtr session)
    {
        var load = default(GgufTranscribeNative.ModelLoadParams);
        GgufTranscribeNative.ModelLoadParamsInit(ref load);
        // Named explicitly, never AUTO: a model that silently landed on the
        // CPU would only show up as a slow dictation.
        load.Backend = (int)(gpu != IntPtr.Zero ? GgufTranscribeNative.Backend.Vulkan : GgufTranscribeNative.Backend.Cpu);
        load.Device = gpu;
        var sessionParams = default(GgufTranscribeNative.SessionParams);
        GgufTranscribeNative.SessionParamsInit(ref sessionParams);
        // On a GPU only a per-token decoder runs on the CPU, and the library's
        // default of up to eight spinning workers stalls it on a busy PC. Hex's
        // choice and measurement, as on the Mac (GGUFEngine.swift).
        sessionParams.Threads = gpu != IntPtr.Zero ? 1 : 0;
        var opened = IntPtr.Zero;
        var status = gpu != IntPtr.Zero
            ? GuardedAlways(() => GgufTranscribeNative.Open(path, ref load, ref sessionParams, out opened))
            : GgufTranscribeNative.Open(path, ref load, ref sessionParams, out opened);
        session = status == GgufTranscribeNative.Ok ? opened : IntPtr.Zero;
        return status;
    }

    private bool? ContainsSpeech(float[] samples)
    {
        if (!DetectorReady())
        {
            return null;
        }
        var parameters = default(GgufTranscribeNative.VadParams);
        GgufTranscribeNative.VadParamsInit(ref parameters);
        parameters.Threshold = SpeechThreshold;
        parameters.MinSpeechMs = MinSpeechMs;
        if (GgufTranscribeNative.VadRun(_detector, samples, samples.Length, ref parameters) != GgufTranscribeNative.Ok)
        {
            return null;
        }
        var result = default(GgufTranscribeNative.VadResult);
        GgufTranscribeNative.VadResultInit(ref result);
        return GgufTranscribeNative.VadGetResult(_detector, ref result) == GgufTranscribeNative.Ok ? result.SegmentCount > 0 : null;
    }

    /// <summary>Loads the detector on the CPU, where its answers are exact. One failure stands for the session.</summary>
    private bool DetectorReady()
    {
        if (_detector != IntPtr.Zero || _detectorFailed)
        {
            return _detector != IntPtr.Zero;
        }
        StartBackends(detectorOnly: true);
        var load = default(GgufTranscribeNative.ModelLoadParams);
        GgufTranscribeNative.ModelLoadParamsInit(ref load);
        load.Backend = (int)GgufTranscribeNative.Backend.Cpu;
        var path = GgufCatalog.FilePath(_root, LocalModels.SpeechDetector);
        var status = GgufTranscribeNative.ModelLoadFile(path, ref load, out _detectorModel);
        if (status == GgufTranscribeNative.Ok)
        {
            status = GgufTranscribeNative.VadSessionInit(_detectorModel, IntPtr.Zero, out _detector);
        }
        if (status != GgufTranscribeNative.Ok)
        {
            UnloadDetector();
            _detectorFailed = true;
            Log.DetectorFailed(_log, GgufTranscribeNative.Describe(status));
        }
        return _detector != IntPtr.Zero;
    }

    private void UnloadDetector()
    {
        if (_detector != IntPtr.Zero)
        {
            GgufTranscribeNative.VadSessionFree(_detector);
        }
        if (_detectorModel != IntPtr.Zero)
        {
            GgufTranscribeNative.ModelFree(_detectorModel);
        }
        _detector = IntPtr.Zero;
        _detectorModel = IntPtr.Zero;
    }

    private void Report(LocalEngineStatus status)
    {
        if (Interlocked.Exchange(ref _status, status) != status)
        {
            StatusChanged?.Invoke(this, EventArgs.Empty);
        }
    }

    /// <summary>
    /// Registers the compute backends, once per process. After a GPU crash on
    /// an earlier launch of this build, only the CPU may register, so the
    /// Vulkan module is never even opened.
    /// </summary>
    /// <param name="detectorOnly">
    /// The speech detector asks, and runs on the CPU. With no model on this PC it
    /// is all there is, and a cloud user's GPU driver is left alone.
    /// </param>
    private void StartBackends(bool detectorOnly)
    {
        if (_backendsReady)
        {
            return;
        }
        if (GgufTranscribeNative.AbiMismatch() is { } mismatch)
        {
            throw Failure(mismatch);
        }

        // CPU means no GPU driver is opened at all: it may be the driver that hangs.
        // Which backends may register is fixed for the process, so a later
        // choice of the GPU waits for a restart, and says so.
        _startedCpuOnly = _preference() == GgufDevice.Cpu || (detectorOnly && !_hasModel());
        _gpuCrashed = !_startedCpuOnly && _guard.Resolve(GgufDevice.Auto) == GgufDevice.Cpu;
        var gpuAllowed = !_startedCpuOnly && !_gpuCrashed;
        if (_gpuCrashed)
        {
            Log.GpuGuardTripped(_log, _guard.MarkerPath);
        }
        // Before the runtime's first Vulkan call, which is the init below.
        var layers = Environment.GetEnvironmentVariable(VulkanLayers.Variable);
        if (gpuAllowed && VulkanLayers.Default(layers) is { } withoutImplicit)
        {
            Environment.SetEnvironmentVariable(VulkanLayers.Variable, withoutImplicit);
            layers = withoutImplicit;
        }
        var parameters = default(GgufTranscribeNative.BackendInitParams);
        GgufTranscribeNative.BackendInitParamsInit(ref parameters);
        parameters.AllowedBackends = gpuAllowed ? GgufTranscribeNative.BackendMaskAll : GgufTranscribeNative.BackendMaskCpu;
        var status = gpuAllowed
            ? GuardedAlways(() => GgufTranscribeNative.InitBackendsEx(ref parameters))
            : GgufTranscribeNative.InitBackendsEx(ref parameters);
        if (status != GgufTranscribeNative.Ok)
        {
            throw Failure($"no compute device: {GgufTranscribeNative.Describe(status)}");
        }
        _gpuAvailable = gpuAllowed && GgufTranscribeNative.BackendAvailable(GgufTranscribeNative.Backend.Vulkan) != 0;
        _backendsReady = true;
        var version = GgufTranscribeNative.Text(GgufTranscribeNative.Version()) ?? "?";
        Log.BackendsStarted(_log, version, _gpuAvailable ? "Vulkan" : "the CPU");
        if (_gpuAvailable)
        {
            Log.LayerFilter(_log, VulkanLayers.Variable, layers ?? string.Empty);
        }
    }

    /// <summary>Runs driver code under the guard until the GPU has completed one run.</summary>
    private int Guarded(Func<int> work) => !_onGpu || _gpuProven ? work() : GuardedAlways(work);

    private int GuardedAlways(Func<int> work)
    {
        var result = 0;
        _guard.Guard(() => result = work());
        return result;
    }

    private void Unload()
    {
        if (_session != IntPtr.Zero)
        {
            GgufTranscribeNative.SessionFree(_session);
        }
        _session = IntPtr.Zero;
        _onGpu = false;
        _gpuName = null;
        if (_loadedId is not null)
        {
            _loadedId = null;
            Report(new LocalEngineStatus(null, null, null));
        }
    }

    private static TranscriptionException Failure(string detail, Exception? inner = null) =>
        new(TranscriptionErrorKind.LocalModel, detail, innerException: inner);

    private static partial class Log
    {
        [LoggerMessage(Level = LogLevel.Information, Message = "transcribe.cpp {Version} started; models run on {Device}")]
        public static partial void BackendsStarted(ILogger logger, string version, string device);

        [LoggerMessage(Level = LogLevel.Information, Message = "Vulkan layers: {Variable}={Filter}")]
        public static partial void LayerFilter(ILogger logger, string variable, string filter);

        [LoggerMessage(Level = LogLevel.Warning, Message = "A GPU start crashed this build before ({Marker}); models run on the CPU")]
        public static partial void GpuGuardTripped(ILogger logger, string marker);

        [LoggerMessage(Level = LogLevel.Information, Message = "Loaded {Model} on {Backend}")]
        public static partial void Loaded(ILogger logger, string model, string backend);

        [LoggerMessage(Level = LogLevel.Error, Message = "{Model} would not load on the GPU ({Reason}); loading on the CPU")]
        public static partial void GpuLoadFailed(ILogger logger, string model, string reason);

        [LoggerMessage(Level = LogLevel.Error, Message = "{Model} failed on the GPU ({Reason}); reloading on the CPU")]
        public static partial void GpuRunFailed(ILogger logger, string model, string reason);

        [LoggerMessage(Level = LogLevel.Information, Message = "The CPU runs {Model} faster than {Device} ({Reason})")]
        public static partial void CpuFaster(ILogger logger, string model, string device, string reason);

        [LoggerMessage(Level = LogLevel.Warning, Message = "The speech detector is unavailable ({Reason}); recordings are not checked for speech")]
        public static partial void DetectorFailed(ILogger logger, string reason);

        [LoggerMessage(Level = LogLevel.Warning, Message = "{Model}: {Reason}; keeping the partial transcript")]
        public static partial void PartialTranscript(ILogger logger, string model, string reason);

        [LoggerMessage(Level = LogLevel.Warning, Message = "Could not preload {Model}: {Reason}")]
        public static partial void PrewarmFailed(ILogger logger, string model, string reason);
    }
}
