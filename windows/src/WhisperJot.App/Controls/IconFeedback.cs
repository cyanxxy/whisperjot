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

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace WhisperJot.App.Controls;

/// <summary>An icon button saying it worked: its icon turns into a check for a moment.</summary>
internal static class IconFeedback
{
    // Segoe Fluent Icons: CheckMark.
    private const string Check = "";

    public static void Confirm(object sender)
    {
        if (sender is not Button { Content: FontIcon icon } button || icon.Glyph == Check)
        {
            return;
        }
        var glyph = icon.Glyph;
        icon.Glyph = Check;
        Motion.Pop(icon);
        var timer = button.DispatcherQueue.CreateTimer();
        timer.Interval = TimeSpan.FromMilliseconds((double)Application.Current.Resources["JotConfirmMilliseconds"]);
        timer.IsRepeating = false;
        timer.Tick += (_, _) => icon.Glyph = glyph;
        timer.Start();
    }
}
