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

using System.Numerics;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Hosting;
using Windows.UI.ViewManagement;

namespace WhisperJot.App;

/// <summary>
/// The motion the pill is made of, on the compositor so it stays smooth while
/// the UI thread works. Two rules from the macOS app's MotionTokens: what moves
/// or grows may overshoot; what fades never does. With Windows animations off,
/// nothing here moves.
/// </summary>
internal static class Motion
{
    private static readonly UISettings Settings = new();

    /// <summary>The check arriving: M3's expressive spring.</summary>
    private const float PopDamping = 0.6f;
    private const float PopFrom = 0.4f;
    private const float FadeInFrom = 0.96f;
    private const float HaloTo = 1.9f;
    private const float HaloOpacity = 0.45f;
    private const float ShakeReach = 5;

    private static readonly TimeSpan PopPeriod = TimeSpan.FromMilliseconds(45);
    private static readonly TimeSpan FadeIn = TimeSpan.FromMilliseconds(160);
    private static readonly TimeSpan ShakeDuration = TimeSpan.FromMilliseconds(250);
    private static readonly TimeSpan HaloPeriod = TimeSpan.FromMilliseconds(1400);
    private static readonly TimeSpan SweepPeriod = TimeSpan.FromMilliseconds(1200);
    private static readonly TimeSpan BreathPeriod = TimeSpan.FromMilliseconds(900);

    /// <summary>Windows' Settings › Accessibility › Animation effects switch (UISettings.AnimationsEnabled reference, checked 2026-11-16).</summary>
    public static bool Enabled => Settings.AnimationsEnabled;

    /// <summary>New content settling in: a fade with a hint of growth.</summary>
    public static void Appear(UIElement element)
    {
        var visual = ElementCompositionPreview.GetElementVisual(element);
        visual.StopAnimation(nameof(Visual.Opacity));
        visual.StopAnimation(nameof(Visual.Scale));
        visual.Opacity = 1;
        visual.Scale = Vector3.One;
        if (!Enabled)
        {
            return;
        }
        Centre(element, visual);
        var compositor = visual.Compositor;
        var fade = compositor.CreateScalarKeyFrameAnimation();
        fade.InsertKeyFrame(0, 0);
        fade.InsertKeyFrame(1, 1, Decelerate(compositor));
        fade.Duration = FadeIn;
        var grow = compositor.CreateVector3KeyFrameAnimation();
        grow.InsertKeyFrame(0, new Vector3(FadeInFrom, FadeInFrom, 1));
        grow.InsertKeyFrame(1, Vector3.One, Decelerate(compositor));
        grow.Duration = FadeIn;
        visual.StartAnimation(nameof(Visual.Opacity), fade);
        visual.StartAnimation(nameof(Visual.Scale), grow);
    }

    /// <summary>A glyph landing with a bounce: success, a lock, a copied row.</summary>
    public static void Pop(UIElement element)
    {
        var visual = ElementCompositionPreview.GetElementVisual(element);
        visual.StopAnimation(nameof(Visual.Scale));
        visual.Scale = Vector3.One;
        if (!Enabled)
        {
            return;
        }
        Centre(element, visual);
        var spring = visual.Compositor.CreateSpringVector3Animation();
        spring.InitialValue = new Vector3(PopFrom, PopFrom, 1);
        spring.FinalValue = Vector3.One;
        spring.DampingRatio = PopDamping;
        spring.Period = PopPeriod;
        visual.StartAnimation(nameof(Visual.Scale), spring);
    }

    /// <summary>The error shake of the design contract (experience.md §1.6): 250 ms, and only a few pixels.</summary>
    public static void Shake(UIElement element)
    {
        if (!Enabled)
        {
            return; // the colour and the icon carry the meaning
        }
        ElementCompositionPreview.SetIsTranslationEnabled(element, true);
        var visual = ElementCompositionPreview.GetElementVisual(element);
        var shake = visual.Compositor.CreateScalarKeyFrameAnimation();
        shake.InsertKeyFrame(0, 0);
        shake.InsertKeyFrame(0.2f, -ShakeReach);
        shake.InsertKeyFrame(0.4f, ShakeReach);
        shake.InsertKeyFrame(0.6f, -ShakeReach / 2);
        shake.InsertKeyFrame(0.8f, ShakeReach / 2);
        shake.InsertKeyFrame(1, 0);
        shake.Duration = ShakeDuration;
        visual.StartAnimation("Translation.X", shake);
    }

    /// <summary>The ring that leaves the recording dot, over and over, until <see cref="StopHalo"/>.</summary>
    public static void Halo(UIElement element)
    {
        var visual = ElementCompositionPreview.GetElementVisual(element);
        visual.Opacity = 0;
        if (!Enabled)
        {
            return;
        }
        Centre(element, visual);
        var compositor = visual.Compositor;
        var grow = compositor.CreateVector3KeyFrameAnimation();
        grow.InsertKeyFrame(0, new Vector3(1 / HaloTo, 1 / HaloTo, 1));
        grow.InsertKeyFrame(1, Vector3.One, Decelerate(compositor));
        grow.Duration = HaloPeriod;
        grow.IterationBehavior = AnimationIterationBehavior.Forever;
        var fade = compositor.CreateScalarKeyFrameAnimation();
        fade.InsertKeyFrame(0, HaloOpacity);
        fade.InsertKeyFrame(1, 0);
        fade.Duration = HaloPeriod;
        fade.IterationBehavior = AnimationIterationBehavior.Forever;
        visual.StartAnimation(nameof(Visual.Scale), grow);
        visual.StartAnimation(nameof(Visual.Opacity), fade);
    }

    /// <summary>The shimmer crossing the pill while it transcribes, until <see cref="StopSweep"/>.</summary>
    /// <param name="element">The bar that travels.</param>
    /// <param name="reach">How far it travels: the pill's width.</param>
    public static void Sweep(UIElement element, double reach)
    {
        ElementCompositionPreview.SetIsTranslationEnabled(element, true);
        var visual = ElementCompositionPreview.GetElementVisual(element);
        if (!Enabled)
        {
            return; // a still gradient line
        }
        var travel = visual.Compositor.CreateScalarKeyFrameAnimation();
        travel.InsertKeyFrame(0, (float)-reach);
        travel.InsertKeyFrame(1, (float)reach, visual.Compositor.CreateLinearEasingFunction());
        travel.Duration = SweepPeriod;
        travel.IterationBehavior = AnimationIterationBehavior.Forever;
        visual.StartAnimation("Translation.X", travel);
    }

    /// <summary>One slow brightening: the resting indicator saying it is there.</summary>
    public static void Breathe(UIElement element)
    {
        if (!Enabled)
        {
            return;
        }
        var visual = ElementCompositionPreview.GetElementVisual(element);
        var breath = visual.Compositor.CreateScalarKeyFrameAnimation();
        breath.InsertKeyFrame(0, 0);
        breath.InsertKeyFrame(0.5f, 1);
        breath.InsertKeyFrame(0.75f, HaloOpacity);
        breath.InsertKeyFrame(1, 1);
        breath.Duration = BreathPeriod;
        visual.StartAnimation(nameof(Visual.Opacity), breath);
    }

    /// <summary>Stops <see cref="Halo"/>: nothing draws between dictations.</summary>
    public static void StopHalo(UIElement element)
    {
        var visual = ElementCompositionPreview.GetElementVisual(element);
        visual.StopAnimation(nameof(Visual.Scale));
        visual.StopAnimation(nameof(Visual.Opacity));
    }

    /// <summary>Stops <see cref="Sweep"/>.</summary>
    public static void StopSweep(UIElement element)
    {
        // The Translation property only exists on a visual it was enabled on.
        ElementCompositionPreview.SetIsTranslationEnabled(element, true);
        ElementCompositionPreview.GetElementVisual(element).StopAnimation("Translation.X");
    }

    /// <summary>Scales about the middle, and keeps doing so once the element has its size.</summary>
    private static void Centre(UIElement element, Visual visual)
    {
        var middle = visual.Compositor.CreateExpressionAnimation("Vector3(this.Target.Size.X / 2, this.Target.Size.Y / 2, 0)");
        visual.StartAnimation(nameof(Visual.CenterPoint), middle);
    }

    private static CubicBezierEasingFunction Decelerate(Compositor compositor) =>
        compositor.CreateCubicBezierEasingFunction(new Vector2(0.05f, 0.7f), new Vector2(0.1f, 1));
}
