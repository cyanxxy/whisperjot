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
using WhisperJot.Core.Settings;

namespace WhisperJot.App.Pages;

/// <summary>One Dictionary entry as the list shows it.</summary>
public sealed partial class DictionaryRow
{
    // Segoe Fluent Icons: FavoriteStar, FavoriteStarFill.
    private const string StarOutline = "\uE734";
    private const string StarFilled = "\uE735";

    internal DictionaryRow(DictionaryEntry entry)
    {
        Entry = entry;
        Id = entry.Id.ToString();
        Term = entry.Term;
        var inactive = (double)Application.Current.Resources["JotInactiveIconOpacity"];
        StarGlyph = entry.Starred ? StarFilled : StarOutline;
        StarOpacity = entry.Starred ? 1 : inactive;
        StarHelp = entry.Starred ? $"Unstar {entry.Term}" : $"Star {entry.Term}";
        EditHelp = $"Edit {entry.Term}";
        var learned = entry.Source == DictionarySource.Auto;
        Detail = (entry.Misspelling, learned) switch
        {
            ({ } heard, true) => $"Learned from your edits · heard as \"{heard}\"",
            ({ } heard, false) => $"Heard as \"{heard}\"",
            (null, true) => "Learned from your edits",
            _ => "",
        };
        DetailVisibility = Detail.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        RemoveHelp = learned ? "Learned from your edits; remove it to undo" : "Remove this word";
        CasingOpacity = entry.EnforcesCasing ? 1 : inactive;
        CasingHelp = entry.EnforcesCasing
            ? $"Always written \"{entry.Term}\", whatever casing the model heard"
            : $"Casing not enforced; turn on to always write \"{entry.Term}\" exactly";
    }

    internal DictionaryEntry Entry { get; }

    public string Id { get; }

    public string Term { get; }

    public string StarGlyph { get; }

    public double StarOpacity { get; }

    public string StarHelp { get; }

    /// <summary>What a screen reader calls the edit button: "Edit" alone names no word.</summary>
    public string EditHelp { get; }

    public string Detail { get; }

    public Visibility DetailVisibility { get; }

    public string RemoveHelp { get; }

    public double CasingOpacity { get; }

    public string CasingHelp { get; }

    /// <summary>What a screen reader calls the row.</summary>
    public override string ToString() => Term;
}
