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

/// <summary>Network budgets (F7). Pinned by shared/vectors/timeout-policy.json.</summary>
public static class TimeoutPolicy
{
    /// <summary>
    /// How long to wait after the end of a live turn for the server's final
    /// transcript. Generous, because the alternative is re-uploading audio that
    /// was already streamed, but bounded, because the user is watching the pill.
    /// </summary>
    public static readonly TimeSpan LiveFinal = TimeSpan.FromSeconds(6);

    /// <summary>TCP and TLS connect budget before an attempt is abandoned.</summary>
    public static readonly TimeSpan Connect = TimeSpan.FromSeconds(5);

    /// <summary>Time to the first response byte after the request body is sent.</summary>
    public static readonly TimeSpan TimeToFirstByte = TimeSpan.FromSeconds(10);

    /// <summary>Longest gap between streamed chunks once a response has begun.</summary>
    public static readonly TimeSpan InterChunkStall = TimeSpan.FromSeconds(10);

    /// <summary>When the pill switches to its "still working" state.</summary>
    public static readonly TimeSpan SlowStateUI = TimeSpan.FromSeconds(3);

    /// <summary>
    /// The overall deadline for one request. It grows gently with the audio:
    /// a 5 s clip gets 31 s, a 10-minute clip 2.5 minutes. Never the unbounded
    /// "twice the duration" formula, which gave a ten-minute clip twenty.
    /// </summary>
    public static TimeSpan OverallDeadline(TimeSpan audioDuration) =>
        TimeSpan.FromSeconds(30 + (audioDuration.TotalSeconds / 4));
}
