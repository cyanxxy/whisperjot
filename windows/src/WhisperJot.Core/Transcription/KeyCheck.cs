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
// limitations under the License.

namespace WhisperJot.Core.Transcription;

/// <summary>
/// Why a key check came out as it did, because "false" is not enough to act on.
/// Onboarding must let someone past a check it could not perform (a captive
/// portal, a VPN coming up) while hard-blocking a key the server actively
/// rejected; collapsing both into one value is what once let a bad key through.
/// </summary>
[System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1034:Nested types should not be visible",
    Justification = "A closed hierarchy (C#'s discriminated-union idiom, mirroring the Swift enum): KeyCheck.X reads as a case, and the cases' plain names would collide at namespace level.")]
public abstract record KeyCheck
{
    private KeyCheck()
    {
    }

    /// <summary>
    /// Whether a status says nothing about the key: the service is down, slow, or
    /// was asked too often. A 429 read as a refusal told people that checked a
    /// key twice that their good key was bad, and left the old one in place.
    /// </summary>
    internal static bool SaysNothing(int status) => status is 408 or 429 or (>= 500 and <= 599);

    /// <summary>The key works.</summary>
    public sealed record Valid : KeyCheck;

    /// <summary>The server answered, and the answer was no. Never advance on this.</summary>
    /// <param name="Message">The server's reason, if it gave one.</param>
    public sealed record Rejected(string? Message) : KeyCheck;

    /// <summary>No answer came back. Not the key's fault: let the user continue.</summary>
    public sealed record Unreachable : KeyCheck;
}
