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
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace WhisperJot.App.Controls;

/// <summary>
/// One setting, as Windows Settings shows it: an icon, what it is and what it
/// does, and the control that changes it as the content.
/// </summary>
public sealed partial class SettingCard : ContentControl
{
    public static readonly DependencyProperty GlyphProperty = DependencyProperty.Register(
        nameof(Glyph), typeof(string), typeof(SettingCard), new PropertyMetadata(""));

    public static readonly DependencyProperty HeaderProperty = DependencyProperty.Register(
        nameof(Header), typeof(string), typeof(SettingCard), new PropertyMetadata(""));

    public static readonly DependencyProperty DescriptionProperty = DependencyProperty.Register(
        nameof(Description), typeof(string), typeof(SettingCard),
        new PropertyMetadata("", (card, _) => ((SettingCard)card).ShowDescription()));

    private FrameworkElement? _description;

    public string Glyph
    {
        get => (string)GetValue(GlyphProperty);
        set => SetValue(GlyphProperty, value);
    }

    public string Header
    {
        get => (string)GetValue(HeaderProperty);
        set => SetValue(HeaderProperty, value);
    }

    public string Description
    {
        get => (string)GetValue(DescriptionProperty);
        set => SetValue(DescriptionProperty, value);
    }

    protected override void OnApplyTemplate()
    {
        base.OnApplyTemplate();
        _description = GetTemplateChild("DescriptionText") as FrameworkElement;
        ShowDescription();
    }

    /// <summary>An empty description would still take a line.</summary>
    private void ShowDescription()
    {
        if (_description is { } description)
        {
            description.Visibility = string.IsNullOrEmpty(Description) ? Visibility.Collapsed : Visibility.Visible;
        }
        // The control carries only the header as its name, so a screen reader
        // said "Sounds, toggle switch, off" and never what the switch does. Help
        // text is where that goes (Expose basic accessibility information, read 2026-12-04).
        switch (Content)
        {
            case Panel panel:
                foreach (var child in panel.Children)
                {
                    AutomationProperties.SetHelpText(child, Description);
                }
                break;
            case DependencyObject control:
                AutomationProperties.SetHelpText(control, Description);
                break;
            default:
                break;
        }
    }
}
