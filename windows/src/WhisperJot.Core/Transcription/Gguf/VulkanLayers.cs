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

/// <summary>
/// Keeps other programs' Vulkan layers out of this process.
/// </summary>
/// <remarks>
/// <para>
/// An implicit layer is one the Vulkan loader adds to every application
/// without being asked: game overlays, screen recorders, frame counters. One
/// of them crashing while the GPU starts takes the process with it, which
/// <see cref="GpuGuard"/> can only answer by keeping that PC on the CPU for
/// the rest of the build. A dictation app draws nothing for an overlay to sit
/// on, so the layers are left out before the first one loads. The practice is
/// Handy's (<c>cjpais/Handy</c>, <c>src-tauri/src/main.rs</c>, MIT), adopted
/// there after overlay crashes on Windows.
/// </para>
/// <para>
/// The variable and its <c>~implicit~</c> value are from the loader's
/// <c>docs/LoaderLayerInterface.md</c>, "Layer Special Case Disable"
/// (KhronosGroup/Vulkan-Loader, read 2026-11-20): it disables every implicit
/// layer and leaves explicit ones alone. Loaders built before the 1.3.234
/// headers do not read it, so there the layers stay and the guard is still
/// the answer. On Windows the loader reads it with
/// <c>GetEnvironmentVariableW</c> (<c>loader/loader_environment.c</c>), so a
/// value set in this process before the runtime's first Vulkan call is seen.
/// </para>
/// <para>
/// The cost: laptop GPU-switching layers are implicit too, so the runtime may
/// be offered the integrated GPU where a vendor layer would have hidden it. A
/// value the user set therefore wins, whatever it is — naming a layer that
/// does not exist keeps every layer.
/// </para>
/// </remarks>
public static class VulkanLayers
{
    /// <summary>The loader's layer-disable filter.</summary>
    public const string Variable = "VK_LOADER_LAYERS_DISABLE";

    /// <summary>The filter value that disables every implicit layer.</summary>
    public const string Implicit = "~implicit~";

    /// <summary>What to set <see cref="Variable"/> to, or null to leave the user's own value alone.</summary>
    /// <param name="current">The variable's value in this process, if it has one.</param>
    public static string? Default(string? current) => string.IsNullOrEmpty(current) ? Implicit : null;
}
