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

namespace WhisperJot.Platform.Windows;

// The pinned transcribe.h at af4ea6d, checked 2026-12-26. Handles are
// integer identities only. Nothing here loads a native module or model.
internal static class GgufTranscribeNative
{
    /* codes */

    internal struct BackendInitParams { internal uint AllowedBackends; }
    internal struct ModelLoadParams { internal int Backend; internal IntPtr Device; }
    internal struct SessionParams { internal int Threads; }
    internal struct DeviceInfo
    {
        internal DeviceType Type;
        internal string? Name, Description, Kind, DeviceId;
    }
    internal struct VadParams { internal double Threshold; internal int MinSpeechMs; }
    internal struct VadResult { internal int SegmentCount; }

    internal static readonly Dictionary<IntPtr, IntPtr> Sessions = [];
    internal static readonly List<(string Path, bool Gpu)> Opens = [];
    internal static readonly List<(bool Gpu, string? Language)> Runs = [];
    internal static readonly Queue<(int Status, string Words)> Script = [];
    internal static Action? DuringRun, DuringDetector;
    internal static string? Marker;
    internal static bool Integrated, RejectGpuLoad, Available;
    internal static TimeSpan? GpuTime, CpuTime;
    internal static int Reads;
    internal static uint Allowed;
    private static int _next;
    private static bool _active;
    private static string _words = "";

    internal static void Reset(string marker)
    {
        Assert.Empty(Sessions);
        Assert.False(_active);
        Marker = marker;
        Opens.Clear();
        Runs.Clear();
        Script.Clear();
        DuringRun = DuringDetector = null;
        Available = true;
        Integrated = RejectGpuLoad = false;
        GpuTime = CpuTime = null;
        Allowed = 0;
        Reads = 0;
        _words = "previous";
    }

    internal static string? GetVariable(string key) => null;
    internal static void SetVariable(string key, string value) {}
    internal static string? AbiMismatch() => null;
    internal static string Describe(int status) => $"code {status}";
    internal static string? Text(string? value) => value;
    internal static string Version() => "fixture";
    internal static void BackendInitParamsInit(ref BackendInitParams p) => p = default;
    internal static int InitBackendsEx(ref BackendInitParams p)
    {
        Allowed = p.AllowedBackends;
        if (Allowed == BackendMaskAll) { Assert.True(File.Exists(Marker)); }
        return Ok;
    }
    internal static byte BackendAvailable(Backend device) => Available ? (byte)1 : (byte)0;
    internal static int DeviceCount() => 1;
    internal static IntPtr DeviceGet(int index) => 1;
    internal static void DeviceInfoInit(ref DeviceInfo info) => info = default;
    internal static int DeviceGetInfo(IntPtr device, ref DeviceInfo info)
    {
        info = new DeviceInfo
        {
            Type = Integrated ? DeviceType.IntegratedGpu : DeviceType.Gpu,
            Description = "display", Name = "device", Kind = "vulkan", DeviceId = "1",
        };
        return Ok;
    }

    internal static void ModelLoadParamsInit(ref ModelLoadParams p) => p = default;
    internal static void SessionParamsInit(ref SessionParams p) => p = default;
    internal static int Open(string path, ref ModelLoadParams load, ref SessionParams options, out IntPtr session)
    {
        bool gpu = load.Device != IntPtr.Zero;
        Assert.False(_active);
        Assert.Equal(gpu ? 1 : 0, options.Threads);
        Assert.Equal((int)(gpu ? Backend.Vulkan : Backend.Cpu), load.Backend);
        if (gpu) { Assert.True(File.Exists(Marker)); }
        Opens.Add((path, gpu));
        session = IntPtr.Zero;
        if (gpu && RejectGpuLoad) { return ErrBackend; }
        session = ++_next;
        Sessions.Add(session, load.Device);
        return Ok;
    }
    internal static void SessionFree(IntPtr session)
    {
        Assert.False(_active);
        Assert.True(Sessions.Remove(session));
    }
    internal static IntPtr GetModel(IntPtr session) => session;
    internal static IntPtr ModelDevice(IntPtr model) => Sessions[model];
    internal static string ModelBackend(IntPtr model) => Sessions[model] == IntPtr.Zero ? "CPU" : "GPU";
    internal static TimeSpan? WarmTime(IntPtr session) => Sessions[session] == IntPtr.Zero ? CpuTime : GpuTime;

    internal static int Run(IntPtr session, string? language)
    {
        Assert.False(_active);
        _active = true;
        try
        {
            Runs.Add((Sessions[session] != IntPtr.Zero, language));
            DuringRun?.Invoke();
            var (status, words) = Script.Dequeue();
            if (status is Ok or ErrOutputTruncated or ErrOutputRepetition or ErrAborted) { _words = words; }
            return status;
        }
        finally { _active = false; }
    }
    internal static string FullText(IntPtr session)
    {
        Assert.True(Sessions.ContainsKey(session));
        Reads++;
        return _words;
    }

    internal static int ModelLoadFile(string path, ref ModelLoadParams load, out IntPtr model)
    {
        Assert.Equal((int)Backend.Cpu, load.Backend);
        model = 99;
        return Ok;
    }
    internal static int VadSessionInit(IntPtr model, IntPtr options, out IntPtr detector) { detector = 100; return Ok; }
    internal static void VadSessionFree(IntPtr detector) => Assert.False(_active);
    internal static void ModelFree(IntPtr model) => Assert.False(_active);
    internal static void VadParamsInit(ref VadParams p) => p = default;
    internal static void VadResultInit(ref VadResult p) => p = default;
    internal static int VadRun(IntPtr detector, float[] samples, int length, ref VadParams p)
    {
        Assert.False(_active);
        _active = true;
        try
        {
            Assert.Equal(0.4, p.Threshold);
            Assert.Equal(160, p.MinSpeechMs);
            DuringDetector?.Invoke();
            return Ok;
        }
        finally { _active = false; }
    }
    internal static int VadGetResult(IntPtr detector, ref VadResult p) { p.SegmentCount = 1; return Ok; }
}
