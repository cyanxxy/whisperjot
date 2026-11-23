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

using System.Collections.ObjectModel;

namespace WhisperJot.Core.Presentation;

/// <summary>
/// Brings a shown list up to date by the changes it needs rather than by
/// replacing it. A replaced list loses its scroll position and cannot animate:
/// deleting one row redraws them all.
/// </summary>
public static class RowSync
{
    /// <summary>Makes <paramref name="rows"/> equal to <paramref name="target"/>.</summary>
    /// <typeparam name="T">The row type.</typeparam>
    /// <param name="rows">The list on screen.</param>
    /// <param name="target">What it should show; ids must be unique.</param>
    /// <param name="id">What makes two rows the same row.</param>
    /// <param name="unchanged">Whether the shown row still reads as the new one does, and so can stay.</param>
    public static void Apply<T>(
        ObservableCollection<T> rows, IReadOnlyList<T> target, Func<T, string> id, Func<T, T, bool> unchanged)
    {
        var places = new Dictionary<string, int>(StringComparer.Ordinal);
        for (var i = 0; i < target.Count; i++)
        {
            places[id(target[i])] = i;
        }
        for (var i = rows.Count - 1; i >= 0; i--)
        {
            if (!places.ContainsKey(id(rows[i])))
            {
                rows.RemoveAt(i);
            }
        }
        for (var i = 0; i < target.Count; i++)
        {
            var row = target[i];
            var at = IndexOf(rows, id(row), i, id);
            if (at < 0)
            {
                rows.Insert(i, row);
                continue;
            }
            if (at == i + 1)
            {
                // The row above it is the one that moved, down to its own place:
                // pulling the rest up past it would be a move for every one of them.
                rows.Move(i, Math.Min(places[id(rows[i])], rows.Count - 1));
            }
            else if (at != i)
            {
                rows.Move(at, i);
            }
            if (!unchanged(rows[i], row))
            {
                rows[i] = row;
            }
        }
    }

    private static int IndexOf<T>(ObservableCollection<T> rows, string wanted, int from, Func<T, string> id)
    {
        for (var i = from; i < rows.Count; i++)
        {
            if (string.Equals(id(rows[i]), wanted, StringComparison.Ordinal))
            {
                return i;
            }
        }
        return -1;
    }
}
