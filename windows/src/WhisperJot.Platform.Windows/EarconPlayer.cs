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

using Windows.Win32;
using Windows.Win32.Media.Audio;
using WhisperJot.Core.Presentation;

namespace WhisperJot.Platform.Windows;

/// <summary>
/// Plays the earcons, the same sound files the macOS app ships. PlaySound is
/// asynchronous and plays one sound at a time, so a new cue cuts off the last
/// one instead of piling up, which is the right behaviour for quick sessions.
/// </summary>
public sealed class EarconPlayer
{
    private readonly string _folder;

    /// <summary>Plays the .wav files in <paramref name="folder"/> (start.wav, stop.wav, …).</summary>
    public EarconPlayer(string folder)
    {
        _folder = folder;
    }

    /// <summary>Plays <paramref name="earcon"/> without waiting for it.</summary>
    public void Play(Earcon earcon)
    {
        var path = Path.Combine(_folder, FileName(earcon));
        if (!File.Exists(path))
        {
            return; // a missing sound is never worth a failure
        }
        // SND_NODEFAULT: never fall back to the system "ding".
        PInvoke.PlaySound(path, null, SND_FLAGS.SND_FILENAME | SND_FLAGS.SND_ASYNC | SND_FLAGS.SND_NODEFAULT);
    }

    /// <summary>The file names the macOS app's Sounds folder uses.</summary>
    private static string FileName(Earcon earcon) => earcon switch
    {
        Earcon.Start => "start.wav",
        Earcon.Stop => "stop.wav",
        Earcon.Lock => "lock.wav",
        Earcon.Success => "success.wav",
        Earcon.Cancel => "cancel.wav",
        Earcon.Error => "error.wav",
        _ => throw new ArgumentOutOfRangeException(nameof(earcon), earcon, null),
    };
}
