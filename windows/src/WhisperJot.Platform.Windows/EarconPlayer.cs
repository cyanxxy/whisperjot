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
using Windows.Win32.Foundation;
using Windows.Win32.Media.Audio;
using WhisperJot.Core.Transcription;
using WhisperJot.Core.Presentation;

namespace WhisperJot.Platform.Windows;

/// <summary>
/// Plays the earcons, the same sound files the macOS app ships. Each file is
/// read into memory once, at construction, so a cue costs no disk access on
/// the UI thread (the start cue fires as the microphone opens) and winmm need
/// not open and parse the file before it can start. PlaySound is asynchronous
/// and plays one sound at a time, so a new cue cuts off the last one instead
/// of piling up, which is the right behaviour for quick sessions. At launch it
/// plays a moment of silence, so the output device is already open when the
/// first dictation's cue fires (macOS measured that first play at 45–475 ms on
/// USB and Bluetooth outputs).
/// </summary>
public sealed class EarconPlayer
{
    private static readonly TimeSpan WarmUpLength = TimeSpan.FromSeconds(0.25);

    // SND_MEMORY with SND_ASYNC needs the buffer valid until the sound ends
    // (PlaySound docs, Remarks, checked 2026-11-16). The buffers live on the
    // pinned object heap for the player's lifetime, so no cue can outlive one.
    private readonly byte[]?[] _sounds;
    private readonly byte[] _silence;

    /// <summary>Loads the .wav files in <paramref name="folder"/> (start.wav, stop.wav, …).</summary>
    public EarconPlayer(string folder)
    {
        var earcons = Enum.GetValues<Earcon>();
        _sounds = new byte[earcons.Length][];
        foreach (var earcon in earcons)
        {
            _sounds[(int)earcon] = Load(Path.Combine(folder, FileName(earcon)));
        }
        _silence = Pinned(WavEncoder.Silence(WarmUpLength));
    }

    /// <summary>
    /// Opens the sound output by playing silence. Call it before the hotkey is
    /// live, so no cue can be playing yet for the silence to cut off.
    /// </summary>
    public void WarmOutput() => PlayAsync(_silence);

    /// <summary>Plays <paramref name="earcon"/> without waiting for it.</summary>
    public void Play(Earcon earcon)
    {
        if (_sounds[(int)earcon] is not { } sound)
        {
            return; // a missing sound is never worth a failure
        }
        PlayAsync(sound);
    }

    private static unsafe void PlayAsync(byte[] sound)
    {
        fixed (byte* bytes = sound)
        {
            // SND_NODEFAULT: never fall back to the system "ding".
            PInvoke.PlaySound(new PCWSTR((char*)bytes), HMODULE.Null, SND_FLAGS.SND_MEMORY | SND_FLAGS.SND_ASYNC | SND_FLAGS.SND_NODEFAULT);
        }
    }

    private static byte[] Pinned(byte[] sound)
    {
        var pinned = GC.AllocateUninitializedArray<byte>(sound.Length, pinned: true);
        sound.CopyTo(pinned, 0);
        return pinned;
    }

    private static byte[]? Load(string path)
    {
        try
        {
            using var file = File.OpenRead(path);
            var bytes = GC.AllocateUninitializedArray<byte>(checked((int)file.Length), pinned: true);
            file.ReadExactly(bytes);
            return bytes;
        }
        catch (IOException)
        {
            return null; // missing or unreadable: that cue stays silent
        }
        catch (UnauthorizedAccessException)
        {
            return null;
        }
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
