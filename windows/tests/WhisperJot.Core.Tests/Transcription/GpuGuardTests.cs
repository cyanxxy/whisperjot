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

using WhisperJot.Core.Transcription.Gguf;

namespace WhisperJot.Core.Tests.Transcription;

/// <summary>
/// The guard that survives a GPU driver crash. The failure it protects
/// against cannot be simulated — the process dies — so what is tested is the
/// marker's lifecycle: left behind by a process that never returned, honoured
/// on the next launch, and not held against a different build.
/// </summary>
public sealed class GpuGuardTests : IDisposable
{
    private readonly string root =
        Path.Combine(Path.GetTempPath(), "gpu-guard-" + Guid.NewGuid().ToString("N"));

    private GpuGuard Guard(string version = "1.0.0") =>
        new(new FileLayoutRoot(this.root), version);

    public void Dispose()
    {
        try
        {
            Directory.Delete(this.root, recursive: true);
        }
        catch (DirectoryNotFoundException)
        {
        }
    }

    [Fact]
    public void AFreshInstallUsesTheGpu()
    {
        Assert.False(this.Guard().CrashedBefore());
        Assert.Equal(GgufDevice.Auto, this.Guard().Resolve(GgufDevice.Auto));
    }

    [Fact]
    public void ASuccessfulStartLeavesNoMarker()
    {
        var guard = this.Guard();
        guard.Guard(() => { });
        Assert.False(guard.CrashedBefore());
        Assert.False(File.Exists(guard.MarkerPath));
    }

    /// <summary>
    /// A driver crash takes the process with it, so the marker is still there
    /// when the app next starts. This is that state, written directly.
    /// </summary>
    [Fact]
    public void AMarkerFromThisBuildForcesTheCpu()
    {
        var guard = this.Guard();
        Directory.CreateDirectory(this.root);
        File.WriteAllText(guard.MarkerPath, "1.0.0");

        Assert.True(guard.CrashedBefore());
        Assert.Equal(GgufDevice.Cpu, guard.Resolve(GgufDevice.Auto));
    }

    /// <summary>
    /// Even an explicit GPU choice loses to the guard: honouring it would
    /// crash the app on launch, which is worse than being slow.
    /// </summary>
    [Fact]
    public void AnExplicitGpuChoiceStillLosesToTheGuard()
    {
        var guard = this.Guard();
        Directory.CreateDirectory(this.root);
        File.WriteAllText(guard.MarkerPath, "1.0.0");

        Assert.Equal(GgufDevice.Cpu, guard.Resolve(GgufDevice.Gpu));
    }

    /// <summary>
    /// An update gets a fresh try — a crash in one build says nothing about
    /// the next, and the alternative is CPU-only forever on that machine.
    /// </summary>
    [Fact]
    public void AMarkerFromAnotherBuildIsForgotten()
    {
        var old = this.Guard("0.9.0");
        Directory.CreateDirectory(this.root);
        File.WriteAllText(old.MarkerPath, "0.9.0");

        var updated = this.Guard("1.0.0");
        Assert.False(updated.CrashedBefore());
        Assert.False(File.Exists(updated.MarkerPath), "the stale marker is cleared, not left to confuse a later read");
    }

    /// <summary>
    /// An exception is not a driver crash: the caller already knows, and
    /// leaving the marker would wrongly force the CPU next launch.
    /// </summary>
    [Fact]
    public void AThrowingStartClearsTheMarker()
    {
        var guard = this.Guard();
        Assert.Throws<InvalidOperationException>(
            () => guard.Guard(() => throw new InvalidOperationException("no device")));

        Assert.False(guard.CrashedBefore());
    }
}
