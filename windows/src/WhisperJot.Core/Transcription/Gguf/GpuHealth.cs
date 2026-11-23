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

using System.Text.Json;
using System.Text.Json.Serialization;

namespace WhisperJot.Core.Transcription.Gguf;

/// <summary>A GPU that should be left alone, and why.</summary>
/// <param name="Device">The device, as the runtime describes it.</param>
/// <param name="Model">The model it was slow with; null for a failure, which is the device's own.</param>
/// <param name="Version">The app version that saw it: a new one gets a fresh try.</param>
/// <param name="Reason">What happened, for the log and Settings.</param>
public sealed record GpuFailure(string Device, string? Model, string Version, string Reason)
{
    /// <summary>It worked, but slower than the CPU, rather than failing.</summary>
    [JsonIgnore]
    public bool Slow => Model is not null;
}

/// <summary>
/// The GPUs that failed or ran slower than the CPU, remembered so that "Auto"
/// goes straight to the CPU there. <see cref="GpuGuard"/> is for the crash that
/// takes the process with it; this is for the failure the process survives.
/// </summary>
/// <remarks>
/// Hex's <c>gpu_health</c> (<c>anomalyco/hex</c> at ae1cdf7, MIT, read
/// 2026-11-23), which also keys a failure on the app's version on Windows. An
/// explicit choice of GPU ignores it, and clears it: the user asked to try again.
/// </remarks>
public sealed class GpuHealth
{
    /// <summary>
    /// An integrated GPU slower than this on a warm 1.5 s run (a fifth of real
    /// time) is timed against the CPU. Hex's <c>SLOW_WARM_MS</c>.
    /// </summary>
    public static readonly TimeSpan SlowWarmRun = TimeSpan.FromMilliseconds(300);

    /// <summary>At most this many are remembered; the oldest go first.</summary>
    internal const int Kept = 16;

    private readonly string _path;
    private readonly string _version;

    /// <summary>The record under <paramref name="root"/>.</summary>
    /// <param name="root">The app's data folder.</param>
    /// <param name="version">This build's version.</param>
    public GpuHealth(FileLayoutRoot root, string version)
    {
        ArgumentNullException.ThrowIfNull(root);
        _path = Path.Combine(root.Root, "gpu-failures.json");
        _version = version;
    }

    /// <summary>
    /// What this build remembers about <paramref name="device"/> for
    /// <paramref name="model"/>, or null: a failure counts for every model, a
    /// slow run only for the one that was timed.
    /// </summary>
    public GpuFailure? Failure(string device, string model) => Load().LastOrDefault(failure =>
        failure.Device == device && failure.Version == _version && (failure.Model is null || failure.Model == model));

    /// <summary>Remembers that the device failed.</summary>
    public void RememberFailure(string device, string reason) => Remember(new GpuFailure(device, null, _version, reason));

    /// <summary>Remembers that the CPU ran <paramref name="model"/> faster.</summary>
    public void RememberSlow(string device, string model, string reason) => Remember(new GpuFailure(device, model, _version, reason));

    /// <summary>Forgets everything: the user asked for the GPU again.</summary>
    public void Clear() => Save([]);

    private void Remember(GpuFailure failure) =>
        Save([.. Load().Where(old => old.Device != failure.Device || old.Model != failure.Model), failure]);

    private List<GpuFailure> Load()
    {
        try
        {
            return File.Exists(_path)
                ? JsonSerializer.Deserialize(File.ReadAllText(_path), GpuHealthJsonContext.Default.ListGpuFailure) ?? []
                : [];
        }
        catch (Exception e) when (e is JsonException or IOException or UnauthorizedAccessException)
        {
            return []; // Unreadable: the GPU is tried, and fails into the CPU as it did before.
        }
    }

    private void Save(List<GpuFailure> failures)
    {
        try
        {
            if (failures.Count == 0)
            {
                File.Delete(_path);
                return;
            }
            Directory.CreateDirectory(Path.GetDirectoryName(_path)!);
            File.WriteAllText(_path, JsonSerializer.Serialize(
                failures.TakeLast(Kept).ToList(), GpuHealthJsonContext.Default.ListGpuFailure));
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // Not remembered: the next launch finds out again.
        }
    }
}

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase, WriteIndented = true)]
[JsonSerializable(typeof(List<GpuFailure>))]
internal sealed partial class GpuHealthJsonContext : JsonSerializerContext;
