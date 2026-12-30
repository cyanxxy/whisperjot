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

using System.Text.Json.Serialization;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Settings;

/// <summary>
/// The user's settings, persisted as settings.json in the app's data folder.
/// Thread-safe; reads retry an unavailable startup file until it opens.
/// </summary>
public sealed class SettingsStore : ITranscriptionPolicySource, IDisposable
{
    private readonly JsonDocumentFile<SettingsSnapshot> _file;
    private readonly TimeProvider _time;

    /// <summary>Loads settings from <paramref name="layout"/>'s data folder (defaults when absent).</summary>
    public SettingsStore(FileLayout layout, TimeProvider? time = null, ILogger<SettingsStore>? logger = null)
    {
        ArgumentNullException.ThrowIfNull(layout);
        _time = time ?? TimeProvider.System;
        _file = new JsonDocumentFile<SettingsSnapshot>(
            Path.Combine(layout.Root, "settings.json"),
            PreferencesJsonContext.Default.SettingsSnapshot,
            static () => new SettingsSnapshot(),
            (ILogger?)logger ?? NullLogger.Instance,
            _time, quarantineCorrupt: false);
    }

    /// <summary>
    /// Raised after any user-visible change, with the new settings. Runtime
    /// surfaces (pill, hotkey hook, tray) re-render from it so a toggle takes
    /// effect the moment it flips. Gate-trip bookkeeping is exempt: nothing renders it.
    /// It is raised on the thread that made the change, after the write
    /// attempt and outside the file gate. Events can arrive out of order, so
    /// live consumers read Current on their owner thread.
    /// </summary>
    public event EventHandler<SettingsChangedEventArgs>? Changed;

    /// <summary>The settings now.</summary>
    public SettingsSnapshot Current
    {
        get
        {
            _file.TryReload();
            return _file.Current;
        }
    }

    /// <summary>Do not start a provider with placeholder settings.</summary>
    public bool TryLoadSettings() => _file.TryReload();

    /// <summary>Allow a transient file lock at login to clear before starting any services.</summary>
    public async Task<bool> WaitForSettingsAsync(CancellationToken cancellationToken)
    {
        // Four short intervals bound startup delay to one second. Task.Delay with
        // TimeProvider supports cancellation and a virtual clock (.NET 10, 2026-12-27).
        for (var attempt = 0; attempt < 4; attempt++)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (TryLoadSettings())
            {
                return true;
            }
            await Task.Delay(TimeSpan.FromMilliseconds(250), _time, cancellationToken).ConfigureAwait(false);
        }
        return TryLoadSettings();
    }

    /// <summary>Changes settings, e.g. <c>store.Update(s =&gt; s with { SoundsEnabled = false })</c>.</summary>
    /// <returns>The settings after the change.</returns>
    public SettingsSnapshot Update(Func<SettingsSnapshot, SettingsSnapshot> change) => Commit(change).After;

    /// <summary>
    /// Changes settings in one write, like <see cref="Update"/>, for a form
    /// that applies several fields together and must say whether it was saved.
    /// </summary>
    /// <returns>
    /// Whether settings.json now holds the change, written and read back. When
    /// it does not (the disk refused, or the file is unreadable), the change
    /// still applies until the app quits and the next successful write saves it.
    /// </returns>
    public bool UpdateAndSave(Func<SettingsSnapshot, SettingsSnapshot> change)
    {
        var committed = Commit(change);
        // Nothing new, but an earlier write may have been refused: this is the retry.
        return committed.Saved || (ReferenceEquals(committed.Before, committed.After) && _file.Save());
    }

    private DocumentChange<SettingsSnapshot> Commit(Func<SettingsSnapshot, SettingsSnapshot> change)
    {
        ArgumentNullException.ThrowIfNull(change);
        var committed = _file.Commit(change);
        if (!ReferenceEquals(committed.Before, committed.After))
        {
            Changed?.Invoke(this, new SettingsChangedEventArgs(committed.After));
        }
        return committed;
    }

    /// <summary>
    /// Turns the tone pass on or off. A deliberate re-enable is a clean slate:
    /// one stale trip inside the old window must not instantly re-degrade it.
    /// </summary>
    public SettingsSnapshot SetSmartCleanupPass(bool enabled) => Update(s => enabled
        ? s with { SmartCleanupPass = true, GateTrips = [] }
        : s with { SmartCleanupPass = false });

    /// <summary>Pins (or, with null or blank, clears) the model a service transcribes with.</summary>
    public SettingsSnapshot SetModelOverride(TranscriptionProvider provider, string? model) =>
        Update(s => s.WithModelOverride(provider, model));

    /// <summary>
    /// Records a validation-gate rejection and returns how many happened within
    /// <see cref="SettingsSnapshot.GateTripWindow"/>, this one included. Three
    /// mean the tone pass cannot be trusted right now (F11 auto-degrade).
    /// </summary>
    public int RecordGateTrip()
    {
        var now = _time.GetUtcNow();
        var (_, after) = _file.Update(s => s with
        {
            GateTrips = [.. s.GateTrips.Where(trip => now - trip < SettingsSnapshot.GateTripWindow), now],
        });
        return after.GateTrips.Count;
    }

    /// <inheritdoc/>
    TranscriptionPolicy ITranscriptionPolicySource.Current => Current.TranscriptionPolicy;

    /// <inheritdoc/>
    int ITranscriptionPolicySource.RecordGateTrip(DateTimeOffset now) => RecordGateTrip();

    /// <inheritdoc/>
    void ITranscriptionPolicySource.DisableCleanupPass() => SetSmartCleanupPass(false);

    /// <inheritdoc />
    public void Dispose() => _file.Dispose();
}

[JsonSourceGenerationOptions(
    PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase,
    DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    RespectNullableAnnotations = true,
    WriteIndented = true)]
[JsonSerializable(typeof(SettingsSnapshot))]
internal sealed partial class PreferencesJsonContext : JsonSerializerContext;

[JsonSourceGenerationOptions(
    PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase,
    DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    WriteIndented = true)]
[JsonSerializable(typeof(DictionaryDocument))]
[JsonSerializable(typeof(Learning.LearningDocument))]
internal sealed partial class SettingsJsonContext : JsonSerializerContext;

/// <summary>The settings changed.</summary>
public sealed class SettingsChangedEventArgs(SettingsSnapshot settings) : EventArgs
{
    /// <summary>The settings after the change.</summary>
    public SettingsSnapshot Settings { get; } = settings;
}
