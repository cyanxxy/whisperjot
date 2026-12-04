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

/// <summary>Questions the pages ask before something that cannot be taken back, and what they say afterwards.</summary>
internal static class Dialogs
{
    /// <summary>
    /// Whether a question is on screen. Only one ContentDialog may be open on a
    /// thread, and opening a second throws (ContentDialog reference, read
    /// 2026-12-04); every caller is on the UI thread, so a flag is enough.
    /// </summary>
    private static bool _asking;

    /// <summary>Asks; Cancel is the default, so Enter never destroys anything. With a question already open, the answer is no.</summary>
    public static async Task<bool> ConfirmAsync(XamlRoot root, string title, string message, string action, string cancel = "Cancel")
    {
        if (_asking)
        {
            return false;
        }
        _asking = true;
        try
        {
            var dialog = new ContentDialog
            {
                XamlRoot = root,
                Title = title,
                Content = new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap },
                PrimaryButtonText = action,
                CloseButtonText = cancel,
                DefaultButton = ContentDialogButton.Close,
            };
            return await dialog.ShowAsync() == ContentDialogResult.Primary;
        }
        finally
        {
            _asking = false;
        }
    }

    /// <summary>
    /// Says what an action did in an InfoBar, so that a screen reader says it
    /// too. An InfoBar is announced only as it opens: text changed while it is
    /// open is not read out, so it is closed first (InfoBar guidance, read
    /// 2026-12-04). An empty message puts the bar away.
    /// </summary>
    public static void Say(InfoBar bar, string message, InfoBarSeverity severity)
    {
        bar.IsOpen = false;
        bar.Severity = severity;
        bar.Message = message;
        bar.IsOpen = message.Length > 0;
    }
}
