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

using Microsoft.UI.Composition;
using Microsoft.UI.Composition.SystemBackdrops;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;

namespace WhisperJot.App;

/// <summary>
/// Desktop acrylic for a window that never takes focus. The stock
/// DesktopAcrylicBackdrop follows the window's activation, and an inactive
/// window shows the flat fallback colour instead of acrylic: the pill is never
/// activated (it must not steal focus from the app being dictated into), so it
/// would never look like acrylic. This keeps the system's theme and contrast
/// settings and always reports the window as active. (API surface checked in
/// the Windows App SDK 2.x metadata, Microsoft.UI.Xaml and Microsoft.UI, on
/// 2026-11-16.)
/// </summary>
[System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1001:Types that own disposable fields should be disposable",
    Justification = "XAML owns the backdrop; its controller lives from OnTargetConnected to OnTargetDisconnected, which disposes it.")]
public sealed partial class OverlayAcrylicBackdrop : SystemBackdrop
{
    private DesktopAcrylicController? _controller;
    private SystemBackdropConfiguration? _configuration;

    protected override void OnTargetConnected(ICompositionSupportsSystemBackdrop connectedTarget, XamlRoot xamlRoot)
    {
        base.OnTargetConnected(connectedTarget, xamlRoot);
        if (!DesktopAcrylicController.IsSupported())
        {
            return;
        }
        _configuration = new SystemBackdropConfiguration { IsInputActive = true };
        Follow(GetDefaultSystemBackdropConfiguration(connectedTarget, xamlRoot));
        _controller = new DesktopAcrylicController();
        _controller.AddSystemBackdropTarget(connectedTarget);
        _controller.SetSystemBackdropConfiguration(_configuration);
    }

    protected override void OnDefaultSystemBackdropConfigurationChanged(ICompositionSupportsSystemBackdrop target, XamlRoot xamlRoot) =>
        Follow(GetDefaultSystemBackdropConfiguration(target, xamlRoot));

    protected override void OnTargetDisconnected(ICompositionSupportsSystemBackdrop disconnectedTarget)
    {
        base.OnTargetDisconnected(disconnectedTarget);
        if (_controller is { } controller)
        {
            controller.RemoveSystemBackdropTarget(disconnectedTarget);
            controller.Dispose();
            _controller = null;
        }
        _configuration = null;
    }

    /// <summary>Takes the system's theme and contrast, but never its idea of whether the window is active.</summary>
    private void Follow(SystemBackdropConfiguration system)
    {
        if (_configuration is not { } configuration)
        {
            return;
        }
        configuration.Theme = system.Theme;
        configuration.IsHighContrast = system.IsHighContrast;
        configuration.HighContrastBackgroundColor = system.HighContrastBackgroundColor;
    }
}
