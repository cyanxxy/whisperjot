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

namespace WhisperJot.Core.Transcription.Gguf;

/// <summary>Where a GGUF model is loaded.</summary>
public enum GgufDevice
{
    /// <summary>The best GPU that has not failed or run slower than the CPU here, else the CPU.</summary>
    Auto,

    /// <summary>The GPU, whatever was remembered about it. A load that fails still falls back: slow beats losing the words.</summary>
    Gpu,

    /// <summary>The CPU only, so no GPU driver is loaded at all.</summary>
    Cpu,
}

/// <summary>
/// Survives a GPU driver crash, by remembering that one happened.
/// </summary>
/// <remarks>
/// <para>
/// Ported from Hex's <c>gpu_guard</c> (<c>anomalyco/hex</c>,
/// <c>transcription/local_transcriber.rs</c>, MIT). The reason it has to exist
/// is in their comment: <i>a GPU driver crash can't be caught</i>. Bringing up
/// a Vulkan device on Windows can take the whole process down with it — no
/// exception, no catch block, nothing to log. So the only way to learn from it
/// is to write a marker <b>before</b> starting the GPU and clear it after:
/// find the marker still there on the next launch and you know that work
/// killed the process last time.
/// </para>
/// <para>
/// A tripped guard means CPU-only transcription until the app updates (a new
/// version may carry a fixed driver path) or the user deletes the marker. That
/// is slow, and deliberately so — the alternative is an app that crashes on
/// launch forever on that machine.
/// </para>
/// <para>
/// Nothing here touches a GPU or Windows: it is the policy, tested on any OS,
/// and the platform project calls it around its real backend init.
/// </para>
/// </remarks>
public sealed class GpuGuard
{
    private readonly string markerPath;
    private readonly string version;

    /// <summary>Creates a guard over <paramref name="root"/>.</summary>
    /// <param name="root">The app's data folder.</param>
    /// <param name="version">
    /// This build's version. It is written into the marker so an update gets a
    /// fresh try at the GPU: a crash in one build says nothing about the next.
    /// </param>
    public GpuGuard(FileLayoutRoot root, string version)
    {
        ArgumentNullException.ThrowIfNull(root);
        this.markerPath = Path.Combine(root.Root, "gpu-start.marker");
        this.version = version;
    }

    /// <summary>The marker's path, for naming it in a log or a support note.</summary>
    public string MarkerPath => this.markerPath;

    /// <summary>
    /// Whether a previous launch of <em>this</em> build died while starting the
    /// GPU. A marker from an older version is cleared and ignored.
    /// </summary>
    public bool CrashedBefore()
    {
        if (!File.Exists(this.markerPath))
        {
            return false;
        }

        string recorded;
        try
        {
            recorded = File.ReadAllText(this.markerPath).Trim();
        }
        catch (IOException)
        {
            // Unreadable: treat it as present rather than guessing, since the
            // safe direction is the CPU.
            return true;
        }
        catch (UnauthorizedAccessException)
        {
            return true;
        }

        if (string.Equals(recorded, this.version, StringComparison.Ordinal))
        {
            return true;
        }

        // A different build crashed, not this one. Give the GPU another go.
        this.Clear();
        return false;
    }

    /// <summary>
    /// Runs <paramref name="startGpu"/> with the marker in place, clearing it
    /// only once that returns. If the process dies inside it, the marker stays
    /// and <see cref="CrashedBefore"/> reports it next launch.
    /// </summary>
    /// <param name="startGpu">The backend initialisation that may crash.</param>
    public void Guard(Action startGpu)
    {
        ArgumentNullException.ThrowIfNull(startGpu);
        this.Mark();
        try
        {
            startGpu();
        }
        finally
        {
            // Cleared even when it threw: an exception is not a driver crash,
            // and the thrower has already been told. Only a process that never
            // reaches here leaves the marker behind.
            this.Clear();
        }
    }

    /// <summary>Forgets a crash: the user asked for the GPU again, from the next launch.</summary>
    public void Forget() => this.Clear();

    /// <summary>Which device to use, given the preference and the guard.</summary>
    /// <param name="preference">What the user chose.</param>
    /// <returns>
    /// The CPU whenever the guard has tripped, whatever was asked — including
    /// an explicit GPU choice, because honouring it would crash on launch.
    /// </returns>
    public GgufDevice Resolve(GgufDevice preference) =>
        this.CrashedBefore() ? GgufDevice.Cpu : preference;

    private void Mark()
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(this.markerPath)!);
            // The marker is worthless if it is still in a write buffer when
            // the driver takes the machine down with it, so it goes to the
            // disk before the GPU is touched: `Flush(flushToDisk: true)` is
            // the fsync, which neither `File.WriteAllText` nor touching the
            // timestamp performs.
            using var stream = new FileStream(
                this.markerPath, FileMode.Create, FileAccess.Write, FileShare.None);
            stream.Write(System.Text.Encoding.UTF8.GetBytes(this.version));
            stream.Flush(flushToDisk: true);
        }
        catch (IOException)
        {
            // No marker means the GPU is tried again next launch — the same
            // behaviour as before this guard existed.
        }
        catch (UnauthorizedAccessException)
        {
        }
    }

    private void Clear()
    {
        try
        {
            File.Delete(this.markerPath);
        }
        catch (IOException)
        {
        }
        catch (UnauthorizedAccessException)
        {
        }
    }
}
