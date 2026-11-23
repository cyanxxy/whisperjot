// Copyright 2026 Google LLC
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

using System.Globalization;

namespace WhisperJot.Core.Secrets;

/// <summary>An API key as pasted, made into one that can be sent.</summary>
public static class ApiKeyText
{
    /// <summary>
    /// The key without what a copy brings along: spaces and line breaks anywhere
    /// in it, invisible characters, quotes round it, a "Bearer " before it. None
    /// of these is ever part of a key, and any of them makes a good one fail.
    /// </summary>
    public static string Clean(string pasted)
    {
        ArgumentNullException.ThrowIfNull(pasted);
        var text = pasted.Trim().Trim('"', '\'', '`', '“', '”', '‘', '’').Trim();
        const string Scheme = "Bearer ";
        if (text.StartsWith(Scheme, StringComparison.OrdinalIgnoreCase))
        {
            text = text[Scheme.Length..];
        }
        return new string([.. text.Where(c => !char.IsWhiteSpace(c)
            && char.GetUnicodeCategory(c) is not (UnicodeCategory.Format or UnicodeCategory.Control))]);
    }

    /// <summary>
    /// Why a cleaned key cannot be one, or null. A key travels in an HTTP header,
    /// which carries only ASCII; anything else could not even be sent, and read
    /// as a service that could not be reached.
    /// </summary>
    public static string? Problem(string key)
    {
        ArgumentNullException.ThrowIfNull(key);
        return key.Length == 0 ? "Paste a key first."
            : key.All(char.IsAscii) ? null
            : "That has characters no API key has. Copy the key again from where you made it.";
    }
}
