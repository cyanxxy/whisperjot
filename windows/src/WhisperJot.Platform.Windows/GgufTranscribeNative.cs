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
/// Declared against <c>include/transcribe.h</c> (transcribe.cpp 0.4.1, MIT),
/// read 2026-11-08 — the same library the macOS app uses through its Swift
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
        DeviceInfo = 13,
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
    }

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_version")]
    internal static partial IntPtr Version();

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_status_string")]
    internal static partial IntPtr StatusString(int status);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_init_backends_default")]
    internal static partial int InitBackendsDefault();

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

    /// <summary>Loads a model and opens a session against it in one call.</summary>
    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory)]
    [LibraryImport(Library, EntryPoint = "transcribe_open", StringMarshalling = StringMarshalling.Utf8)]
    internal static partial int Open(
        string path, ref ModelLoadParams loadParams, IntPtr sessionParams, out IntPtr session);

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
        IntPtr runParams);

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
            ((int)AbiStruct.DeviceInfo, sizeof(DeviceInfo), nameof(DeviceInfo)),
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
