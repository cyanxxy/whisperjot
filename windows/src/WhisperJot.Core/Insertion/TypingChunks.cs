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

namespace WhisperJot.Core.Insertion;

/// <summary>
/// Where typed text is cut into batches. A batch boundary never falls inside
/// a surrogate pair (half a character each side) or a CRLF: each half of a
/// split CRLF reads as its own line break, so one new line became two.
/// </summary>
public static class TypingChunks
{
    /// <summary>The batches of <paramref name="text"/>, as ranges into it, each at most one unit over <paramref name="size"/>.</summary>
    public static IEnumerable<Range> Split(string text, int size)
    {
        ArgumentNullException.ThrowIfNull(text);
        ArgumentOutOfRangeException.ThrowIfLessThan(size, 1);
        var start = 0;
        while (start < text.Length)
        {
            var end = Math.Min(start + size, text.Length);
            if (end < text.Length
                && (char.IsHighSurrogate(text[end - 1]) || (text[end - 1] == '\r' && text[end] == '\n')))
            {
                end++;
            }
            yield return start..end;
            start = end;
        }
    }
}
