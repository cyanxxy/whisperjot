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

using System.Runtime.InteropServices;
using Microsoft.Extensions.Logging;
using WhisperJot.Core.Transcription;
using WhisperJot.Core.Transcription.Gguf;

namespace WhisperJot.Platform.Windows;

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
public sealed partial class GgufRuntime : ILocalSpeechRuntime, IDisposable
{
    private readonly FileLayoutRoot _root;
    private readonly GpuGuard _guard;
    private readonly ILogger _log;
    private readonly SemaphoreSlim _gate = new(1, 1);

    // Everything below is touched only while _gate is held.
    private bool _backendsReady;
    private bool _gpuAvailable;
    private bool _gpuProven;
    private bool _onCpu;
    private IntPtr _session;
    private string? _loadedId;
    private int _disposed;

    /// <summary>Creates the runtime. Nothing native is touched until the first load.</summary>
    /// <param name="root">The app's data folder: models, and the GPU guard's marker.</param>
    /// <param name="version">This build's version, so an update gets a fresh try at the GPU.</param>
    /// <param name="logger">Where log lines go.</param>
    public GgufRuntime(FileLayoutRoot root, string version, ILogger<GgufRuntime> logger)
    {
        _root = root;
        _guard = new GpuGuard(root, version);
        _log = logger;
    }

    /// <summary>Whether this build carries transcribe.dll, beside the executable where the imports look for it.</summary>
    public static bool IsPresent => File.Exists(Path.Combine(AppContext.BaseDirectory, "transcribe.dll"));

    /// <inheritdoc />
    public async Task<string> TranscribeAsync(
        GgufModel model, float[] samples, IReadOnlyList<string> vocabulary, CancellationToken cancellationToken)
    {
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            // Not cancellable once started: a native run cannot be interrupted
            // halfway, and the gate must stay held until it returns.
            return await Task.Run(() => Native(() => Transcribe(model, samples, vocabulary)), CancellationToken.None)
                .ConfigureAwait(false);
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
    public async Task PrewarmAsync(GgufModel model, CancellationToken cancellationToken)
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
            await Task.Run(() => Native(() => Loaded(model)), CancellationToken.None).ConfigureAwait(false);
        }
        catch (TranscriptionException e)
        {
            Log.PrewarmFailed(_log, model.Id, e.Detail ?? e.Message);
        }
        finally
        {
            _gate.Release();
        }
    }

    /// <summary>Frees the model, so its file can be deleted.</summary>
    public async Task UnloadAsync(CancellationToken cancellationToken)
    {
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            Unload();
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
        // Waits for a run in progress: freeing the session under it would
        // crash the process at the moment it is trying to save its state.
        _gate.Wait();
        Unload();
        _gate.Dispose();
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

    private string Transcribe(GgufModel model, float[] samples, IReadOnlyList<string> vocabulary)
    {
        var session = Loaded(model);
        var status = Run(session, samples, vocabulary, out var text);
        if (status == GgufTranscribeNative.ErrBackend && !_onCpu)
        {
            // Documented as recoverable in-process: free the session and
            // model, reload on the CPU, run again. Slow beats losing the words.
            Log.GpuRunFailed(_log, model.Id, GgufTranscribeNative.Describe(status));
            Unload();
            _onCpu = true;
            session = Loaded(model);
            status = Run(session, samples, vocabulary, out text);
        }

        switch (status)
        {
            case GgufTranscribeNative.Ok:
                return text;
            case GgufTranscribeNative.ErrOutputTruncated or GgufTranscribeNative.ErrOutputRepetition
                or GgufTranscribeNative.ErrAborted when text.Length > 0:
                // The decode stopped early, but what it heard is readable;
                // throwing would discard words the model transcribed.
                Log.PartialTranscript(_log, model.Id, GgufTranscribeNative.Describe(status));
                return text;
            case GgufTranscribeNative.ErrInputTooShort:
                // Nothing was computed and nothing was said.
                return "";
            default:
                throw Failure(GgufTranscribeNative.Describe(status));
        }
    }

    /// <summary>One <c>transcribe_run</c>. The text is read only when the status says this run produced it.</summary>
    private unsafe int Run(IntPtr session, float[] samples, IReadOnlyList<string> vocabulary, out string text)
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
        int status;
        try
        {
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
            foreach (var term in terms)
            {
                Marshal.FreeCoTaskMem(term);
            }
        }
        if (status == GgufTranscribeNative.Ok && _gpuAvailable && !_onCpu)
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
        if (_session != IntPtr.Zero && _loadedId == model.Id)
        {
            return _session;
        }
        Unload();
        StartBackends();

        var path = GgufCatalog.FilePath(_root, model);
        var status = Open(path, gpu: _gpuAvailable && !_onCpu, out var session);
        if (status != GgufTranscribeNative.Ok && _gpuAvailable && !_onCpu)
        {
            Log.GpuLoadFailed(_log, model.Id, GgufTranscribeNative.Describe(status));
            _onCpu = true;
            status = Open(path, gpu: false, out session);
        }
        if (status != GgufTranscribeNative.Ok)
        {
            // The file matched its digest when it was installed, so a load
            // failure usually means it was damaged since; its size alone
            // still says installed, so name the way back.
            throw Failure(
                $"could not load {model.DisplayName} ({GgufTranscribeNative.Describe(status)}). "
                + "Remove it in Settings › Transcription and download it again");
        }
        _session = session;
        _loadedId = model.Id;
        var backend = GgufTranscribeNative.Text(GgufTranscribeNative.ModelBackend(GgufTranscribeNative.GetModel(session)));
        Log.Loaded(_log, model.Id, backend ?? "an unnamed backend");
        return session;
    }

    private int Open(string path, bool gpu, out IntPtr session)
    {
        var load = default(GgufTranscribeNative.ModelLoadParams);
        GgufTranscribeNative.ModelLoadParamsInit(ref load);
        // Named explicitly, never AUTO: a model that silently landed on the
        // CPU would only show up as a slow dictation.
        load.Backend = (int)(gpu ? GgufTranscribeNative.Backend.Vulkan : GgufTranscribeNative.Backend.Cpu);
        var opened = IntPtr.Zero;
        var status = gpu
            ? GuardedAlways(() => GgufTranscribeNative.Open(path, ref load, IntPtr.Zero, out opened))
            : GgufTranscribeNative.Open(path, ref load, IntPtr.Zero, out opened);
        session = opened;
        return status;
    }

    /// <summary>
    /// Registers the compute backends, once per process. After a GPU crash on
    /// an earlier launch of this build, only the CPU may register, so the
    /// Vulkan module is never even opened.
    /// </summary>
    private void StartBackends()
    {
        if (_backendsReady)
        {
            return;
        }
        if (GgufTranscribeNative.AbiMismatch() is { } mismatch)
        {
            throw Failure(mismatch);
        }

        var gpuAllowed = _guard.Resolve(GgufDevice.Auto) != GgufDevice.Cpu;
        if (!gpuAllowed)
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
    private int Guarded(Func<int> work) => !_gpuAvailable || _onCpu || _gpuProven ? work() : GuardedAlways(work);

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
        _loadedId = null;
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

        [LoggerMessage(Level = LogLevel.Warning, Message = "{Model}: {Reason}; keeping the partial transcript")]
        public static partial void PartialTranscript(ILogger logger, string model, string reason);

        [LoggerMessage(Level = LogLevel.Warning, Message = "Could not preload {Model}: {Reason}")]
        public static partial void PrewarmFailed(ILogger logger, string model, string reason);
    }
}
