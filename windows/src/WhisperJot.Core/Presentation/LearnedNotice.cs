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

using WhisperJot.Core.Learning;

namespace WhisperJot.Core.Presentation;

/// <summary>
/// What History says when a fix taught the Dictionary something, and when that
/// is undone. A fix can add a word or only update one the user already had, and
/// saying "Removed" about a word that is still there reads as lost data.
/// </summary>
public static class LearnedNotice
{
    /// <summary>"Learned ‘Kubernetes’ and 2 more".</summary>
    public static string Title(LearnedWords learned)
    {
        ArgumentNullException.ThrowIfNull(learned);
        var more = learned.Entries.Count - 1;
        return more > 0 ? $"Learned ‘{learned.Headline}’ and {more} more" : $"Learned ‘{learned.Headline}’";
    }

    /// <summary>What happened to the Dictionary.</summary>
    public static string Message(LearnedWords learned)
    {
        ArgumentNullException.ThrowIfNull(learned);
        return learned.Entries.Any(learned.UpdatedInPlace) ? "Your Dictionary is updated." : "Added to your Dictionary.";
    }

    /// <summary>What the undo did, in the macOS app's words.</summary>
    public static string Undone(LearnedWords learned)
    {
        ArgumentNullException.ThrowIfNull(learned);
        if (learned.Entries.Count == 0)
        {
            return "No learned changes left to undo";
        }
        if (learned.Entries is not [var entry])
        {
            return learned.Entries.Any(learned.UpdatedInPlace)
                ? $"Undid {learned.Entries.Count} learned dictionary updates"
                : $"Removed {learned.Entries.Count} words from your dictionary";
        }
        return (learned.CasingTurnedOn.Contains(entry.Id), learned.MisspellingAdded.Contains(entry.Id)) switch
        {
            (true, true) => $"Reverted learned changes to ‘{entry.Term}’",
            (true, false) => $"Turned off casing for ‘{entry.Term}’",
            (false, true) => $"Removed learned spelling rule for ‘{entry.Term}’",
            (false, false) => $"Removed ‘{entry.Term}’ from your dictionary",
        };
    }
}
