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

using System.Runtime.InteropServices;

namespace WhisperJot.Platform.Windows;

/// <summary>
/// transcribe.cpp's C surface, as much of it as a whole-clip transcription
/// needs.
/// </summary>
/// <remarks>
/// <para>
/// Declared against <c>include/transcribe.h</c> (transcribe.cpp 0.5.2, MIT),
/// read 2026-12-04 — the same library the macOS app uses through its Swift
/// bindings, here with Vulkan instead of Metal.
/// </para>
/// <para>
/// <c>LibraryImport</c>, not <c>DllImport</c>: source-generated marshalling is
/// what keeps this Native-AOT compatible, which the whole Windows app is built
/// for.
/// </para>
/// <para>
/// Every struct starts with <c>struct_size</c> and is initialised by the
/// library's own <c>*_init</c> function before any field is set. That is the
/// library's ABI contract for growing a struct without breaking callers, so
/// zeroing one ourselves and filling in fields would silently mis-parse on a
/// future version.
/// </para>
/// </remarks>
[System.Diagnostics.CodeAnalysis.SuppressMessage(
    "Security", "CA5393:Use of unsafe DllImportSearchPath value AssemblyDirectory",
    Justification = "transcribe.dll is an app-local native dependency shipped beside the "
        + "executable, so AssemblyDirectory is where it actually is. The rule's preferred "
        + "System32/SafeDirectories cannot find it, and the alternative is the default search "
        + "order, which ALSO searches the working directory — strictly worse. This is the "
        + "narrowest path that resolves our own DLL.")]
internal static partial class GgufTranscribeNative
{
    private const string Library = "transcribe";

    // Every import below pins DllImportSearchPath.AssemblyDirectory:
    // transcribe.dll ships beside the app, and the default search order also
    // looks in the working directory — where anything could leave a DLL of
    // that name for us to load (CA5392).

    /// <summary>TRANSCRIBE_OK.</summary>
    internal const int Ok = 0;

    /// <summary>TRANSCRIBE_ERR_OOM: the device ran out of memory. Recoverable like a failed device.</summary>
    internal const int ErrOutOfMemory = 7;

    /// <summary>TRANSCRIBE_ERR_BACKEND: the compute device failed. Recoverable by reloading on the CPU.</summary>
    internal const int ErrBackend = 8;

    /// <summary>TRANSCRIBE_ERR_UNSUPPORTED_LANGUAGE: the hint names a language the model does not have.</summary>
    internal const int ErrUnsupportedLanguage = 10;

    /// <summary>TRANSCRIBE_ERR_ABORTED.</summary>
    internal const int ErrAborted = 13;

    /// <summary>TRANSCRIBE_ERR_OUTPUT_TRUNCATED: the decode budget ran out; what it heard is readable.</summary>
    internal const int ErrOutputTruncated = 18;

    /// <summary>TRANSCRIBE_ERR_OUTPUT_REPETITION: the output started looping; what it heard is readable.</summary>
    internal const int ErrOutputRepetition = 19;

    /// <summary>TRANSCRIBE_ERR_INPUT_TOO_SHORT: too little audio to decode, which is silence.</summary>
    internal const int ErrInputTooShort = 21;

    /// <summary>TRANSCRIBE_BACKEND_MASK_CPU.</summary>
    internal const uint BackendMaskCpu = 0x00000001u;

    /// <summary>TRANSCRIBE_BACKEND_MASK_ALL.</summary>
    internal const uint BackendMaskAll = 0xFFFFFFFFu;

    /// <summary>TRANSCRIBE_TIMESTAMPS_NONE: dictation needs the words, not where they fell.</summary>
    internal const int TimestampsNone = 0;

    /// <summary>Which compute backend a model is asked to load on.</summary>
    internal enum Backend
    {
        Auto = 0,
        Cpu = 1,
        Metal = 2,
        Vulkan = 3,
        CpuAccel = 4,
        Cuda = 5,
        Rocm = 6,
    }

    /// <summary>How a backend classifies the device it registered.</summary>
    internal enum DeviceType
    {
        Cpu = 0,
        Gpu = 1,
        IntegratedGpu = 2,
        Accelerator = 3,
    }

    /// <summary>Which public struct <c>transcribe_abi_struct_size</c> is asked about.</summary>
    internal enum AbiStruct
    {
        ModelLoadParams = 0,
        SessionParams = 1,
        RunParams = 2,
        DeviceInfo = 13,
        BackendInitParams = 15,
        VadParams = 26,
        VadResult = 27,
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct ModelLoadParams
    {
        internal ulong StructSize;
        internal int Backend;
        internal IntPtr Device;
        // No `[MarshalAs]`: this project disables runtime marshalling, which
        // ignores it. A `bool` field is then one byte, which is what C's
        // `bool` is — and `AbiMismatch` checks that the whole struct lines up.
        internal bool NoMmap;
    }

    /// <summary><c>transcribe_session_params</c>.</summary>
    [StructLayout(LayoutKind.Sequential)]
    internal struct SessionParams
    {
        internal ulong StructSize;
        /// <summary>CPU threads for the ops that run there; 0 lets the library pick.</summary>
        internal int Threads;
        internal int KvType;
        internal int ContextTokens;
    }

    /// <summary>Which backends may register, and where their modules are.</summary>
    [StructLayout(LayoutKind.Sequential)]
    internal struct BackendInitParams
    {
        internal ulong StructSize;
        /// <summary>UTF-8 directory of the backend modules; null is beside transcribe.dll.</summary>
        internal IntPtr ArtifactDir;
        /// <summary>A TRANSCRIBE_BACKEND_MASK_* set. A backend outside it never runs its driver code.</summary>
        internal uint AllowedBackends;
    }

    /// <summary>
    /// <c>transcribe_run_params</c>, every field in the header's order. C
    /// enums are <c>int</c> on every Windows ABI, so they are declared as one.
    /// </summary>
    [StructLayout(LayoutKind.Sequential)]
    internal struct RunParams
    {
        internal ulong StructSize;
        internal int Task;
        internal int Timestamps;
        internal int Pnc;
        internal int Itn;
        internal int Diarize;
        internal IntPtr Language;
        internal IntPtr TargetLanguage;
        internal bool KeepSpecialTags;
        internal IntPtr Family;
        internal int SpecKDrafts;
        /// <summary><c>const char * const *</c>: the Dictionary, in priority order.</summary>
        internal IntPtr Vocabulary;
        internal int VocabularyCount;
        internal IntPtr Prompt;
        internal IntPtr Prefix;
    }

    /// <summary>
    /// One registered compute device, in the field order
    /// <c>transcribe.h</c> declares.
    /// </summary>
    /// <remarks>
    /// <para>
    /// Every field, in order, and never a prefix of them. A caller-filled
    /// struct may be shorter than the library's — that is what
    /// <c>struct_size</c> is for — but this one is handed to
    /// <c>transcribe_device_info_init</c>, which writes the whole of the
    /// library's struct and stamps its own size. A short declaration there
    /// is not a smaller view, it is a write past the end of ours.
    /// </para>
    /// <para>
    /// The pointers are borrowed and owned by the library; copy the strings
    /// out rather than holding them.
    /// </para>
    /// </remarks>
    [StructLayout(LayoutKind.Sequential)]
    internal struct DeviceInfo
    {
        internal ulong StructSize;
        /// <summary>ggml's device name, e.g. "Metal".</summary>
        internal IntPtr Name;
        /// <summary>Human-readable, e.g. "Apple M4 Max".</summary>
        internal IntPtr Description;
        /// <summary>The vendor kind string, e.g. "vulkan".</summary>
        internal IntPtr Kind;
        /// <summary>A stable hardware id (PCI bus id), or null.</summary>
        internal IntPtr DeviceId;
        internal ulong MemoryTotal;
        internal ulong MemoryFree;
        internal DeviceType Type;
        /// <summary>Device UUID (8-4-4-4-12 hex), or null.</summary>
        internal IntPtr DeviceUuid;
    }

    /// <summary><c>transcribe_vad_params</c> (<c>include/transcribe/vad.h</c> at the pinned revision, read 2026-11-23).</summary>
    [StructLayout(LayoutKind.Sequential)]
    internal struct VadParams
    {
        internal ulong StructSize;
        internal double Threshold;
        internal double NegativeThreshold;
        internal int MinSpeechMs;
        internal int MinSilenceMs;
        internal int SpeechPadMs;
        internal int MaxSpeechMs;
    }

    /// <summary><c>transcribe_vad_result</c>.</summary>
    [StructLayout(LayoutKind.Sequential)]
    internal struct VadResult
    {
        internal ulong StructSize;
        internal int ProbabilityCount;
        internal long FirstFrame;
        internal int SegmentCount;
    }

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_version")]
    internal static partial IntPtr Version();

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_status_string")]
    internal static partial IntPtr StatusString(int status);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_backend_init_params_init")]
    internal static partial void BackendInitParamsInit(ref BackendInitParams parameters);

    /// <summary>
    /// Fixes the allowed-backend mask, then loads the backend modules beside
    /// transcribe.dll. Once per process, before the first load.
    /// </summary>
    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_init_backends_ex")]
    internal static partial int InitBackendsEx(ref BackendInitParams parameters);

    /// <summary>Whether a backend of this kind registered a device. C <c>bool</c>, one byte.</summary>
    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_backend_available")]
    internal static partial byte BackendAvailable(Backend kind);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_get_model")]
    internal static partial IntPtr GetModel(IntPtr session);

    /// <summary>The backend the model actually landed on, e.g. "Vulkan" or "CPU". Model-owned.</summary>
    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_model_backend")]
    internal static partial IntPtr ModelBackend(IntPtr model);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_run_params_init")]
    internal static partial void RunParamsInit(ref RunParams parameters);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_device_count")]
    internal static partial int DeviceCount();

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_device_get")]
    internal static partial IntPtr DeviceGet(int index);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_device_info_init")]
    internal static partial void DeviceInfoInit(ref DeviceInfo info);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_device_get_info")]
    internal static partial int DeviceGetInfo(IntPtr device, ref DeviceInfo info);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_model_load_params_init")]
    internal static partial void ModelLoadParamsInit(ref ModelLoadParams parameters);

    /// <summary>The device a loaded model runs on.</summary>
    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_model_device")]
    internal static partial IntPtr ModelDevice(IntPtr model);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_model_load_file", StringMarshalling = StringMarshalling.Utf8)]
    internal static partial int ModelLoadFile(string path, ref ModelLoadParams loadParams, out IntPtr model);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_model_free")]
    internal static partial void ModelFree(IntPtr model);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_vad_params_init")]
    internal static partial void VadParamsInit(ref VadParams parameters);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_vad_result_init")]
    internal static partial void VadResultInit(ref VadResult result);

    /// <summary>A session on a speech-detection model, which must outlive it.</summary>
    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_vad_session_init")]
    internal static partial int VadSessionInit(IntPtr model, IntPtr sessionParams, out IntPtr session);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_vad_session_free")]
    internal static partial void VadSessionFree(IntPtr session);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_vad_run")]
    internal static partial int VadRun(IntPtr session, ReadOnlySpan<float> pcm, int sampleCount, ref VadParams parameters);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_vad_get_result")]
    internal static partial int VadGetResult(IntPtr session, ref VadResult result);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_session_params_init")]
    internal static partial void SessionParamsInit(ref SessionParams parameters);

    /// <summary>Loads a model and opens a session against it in one call.</summary>
    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_open", StringMarshalling = StringMarshalling.Utf8)]
    internal static partial int Open(
        string path, ref ModelLoadParams loadParams, ref SessionParams sessionParams, out IntPtr session);

    /// <summary>Frees the session, and the model it owns when opened this way.</summary>
    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_session_free")]
    internal static partial void SessionFree(IntPtr session);

    /// <summary>
    /// Transcribes 16 kHz mono float samples.
    /// </summary>
    /// <remarks>
    /// A <see cref="ReadOnlySpan{T}"/> of a blittable type is marshalled as a
    /// pinned pointer with no copy and no marshaller type — which is both
    /// faster for a 30-second clip and the shape Native AOT wants.
    /// </remarks>
    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_run")]
    internal static partial int Run(
        IntPtr session,
        ReadOnlySpan<float> pcm,
        int sampleCount,
        ref RunParams runParams);

    /// <summary>The clean transcript. Session-owned; copy before the next run.</summary>
    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_full_text")]
    internal static partial IntPtr FullText(IntPtr session);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_abi_struct_size")]
    internal static partial nuint AbiStructSize(int which);

    /// <summary>
    /// Checks the structs declared here against the library's own sizes.
    /// </summary>
    /// <remarks>
    /// These structs are written by hand against a header, so a field added,
    /// reordered or mistyped is a silent memory bug rather than a compile
    /// error — the Swift side imports the header and cannot have one. The
    /// library reports its own sizes, so the mistake can be caught the first
    /// time the runtime comes up instead of as corruption later. Call it once
    /// before any other entry point.
    /// </remarks>
    /// <returns>Null when every struct matches, else what did not.</returns>
    internal static unsafe string? AbiMismatch()
    {
        // `sizeof`, not `Marshal.SizeOf`: this project disables runtime
        // marshalling, so the marshalled size is not the size the library
        // sees, and comparing it would make a correct binding look wrong
        // (CA1421).
        foreach (var (which, declared, name) in new[]
        {
            ((int)AbiStruct.ModelLoadParams, sizeof(ModelLoadParams), nameof(ModelLoadParams)),
            ((int)AbiStruct.SessionParams, sizeof(SessionParams), nameof(SessionParams)),
            ((int)AbiStruct.RunParams, sizeof(RunParams), nameof(RunParams)),
            ((int)AbiStruct.DeviceInfo, sizeof(DeviceInfo), nameof(DeviceInfo)),
            ((int)AbiStruct.BackendInitParams, sizeof(BackendInitParams), nameof(BackendInitParams)),
            ((int)AbiStruct.VadParams, sizeof(VadParams), nameof(VadParams)),
            ((int)AbiStruct.VadResult, sizeof(VadResult), nameof(VadResult)),
        })
        {
            var actual = (int)AbiStructSize(which);
            // 0 is "unknown id", which an older library may answer; nothing
            // to compare against then.
            if (actual != 0 && actual != declared)
            {
                return $"{name} is {declared} bytes here and {actual} in transcribe.dll";
            }
        }

        return null;
    }

    /// <summary>A NUL-terminated UTF-8 string the library owns, as a managed string.</summary>
    internal static string? Text(IntPtr pointer) =>
        pointer == IntPtr.Zero ? null : Marshal.PtrToStringUTF8(pointer);

    /// <summary>The library's own words for a status code.</summary>
    internal static string Describe(int status) =>
        Text(StatusString(status)) ?? $"status {status}";
}
