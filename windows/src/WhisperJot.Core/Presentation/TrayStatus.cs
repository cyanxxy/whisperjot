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

using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;

namespace WhisperJot.Core.Presentation;

/// <summary>
/// The tray icon's hover text. Windows has no menu bar title to read, so the
/// icon is the whole of the app's resting presence: it says what the session is
/// doing, and when the chosen service has no key, or no model on this PC, it
/// carries the nudge that nothing can work without one.
/// </summary>
/// <remarks>
/// Terminal states are left to the pill, which already shows them with their own
/// timings; the tooltip answers "what is it doing now", so it returns to the
/// plain name as soon as a session ends.
/// </remarks>
public static class TrayStatus
{
    /// <summary>The hover text for <paramref name="state"/>.</summary>
    /// <param name="appName">The app's display name, from its identity.</param>
    /// <param name="state">The coordinator's state.</param>
    /// <param name="service">The chosen service.</param>
    /// <param name="serviceReady">Whether it has its key, or its model on this PC.</param>
    /// <param name="localEnginePresent">Whether this build includes the on-device runtime.</param>
    public static string For(string appName, DictationState state, TranscriptionProvider service, bool serviceReady,
        bool localEnginePresent = true)
    {
        var detail = state switch
        {
            DictationState.Warming or DictationState.Recording { Locked: false } => "Recording",
            DictationState.Recording { Locked: true } => "Recording hands-free",
            DictationState.Finalizing or DictationState.Transcribing => "Transcribing…",
            DictationState.Inserting => "Inserting…",
            _ when serviceReady => null,
            _ when service.RunsOnThisPc() && !localEnginePresent => "On-device transcription unavailable — choose another service in Settings",
            _ when service == TranscriptionProvider.Microsoft => "Set up your Azure resource and API key in Settings",
            _ when service == TranscriptionProvider.Gguf => "Download your model in Settings",
            _ => service.RunsOnThisPc() ? $"Download {service.DisplayName()} in Settings" : "Add your API key in Settings",
        };
        return detail is null ? appName : $"{appName} — {detail}";
    }
}
