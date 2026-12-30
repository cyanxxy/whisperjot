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

using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Microsoft.Extensions.Logging;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Transcription.Gguf;

namespace WhisperJot.Core.Settings;

/// <summary>One committed change to a <see cref="JsonDocumentFile{T}"/>.</summary>
/// <param name="Before">The document before the change.</param>
/// <param name="After">The document after it (the same instance when nothing changed).</param>
/// <param name="Saved">Whether the file now holds <paramref name="After"/> or a later document, read back as written.</param>
internal readonly record struct DocumentChange<T>(T Before, T After, bool Saved)
    where T : class;

/// <summary>
/// One immutable document kept in memory and mirrored to a JSON file. Updates
/// swap the value atomically (compare-and-swap), so readers never see a torn
/// state and never wait; the file write that follows always writes the latest
/// value, so concurrent updates cannot leave an older one on disk.
/// </summary>
internal sealed class JsonDocumentFile<T> : IDisposable
    where T : class
{
    /// <summary>A document and its place in commit order, swapped as one.</summary>
    private sealed record Entry(T Value, long Version);

    private readonly string _path;
    private readonly bool _quarantineCorrupt;
    private readonly JsonTypeInfo<T> _typeInfo;
    private readonly Func<T> _defaults;
    private readonly Func<T, T, T?>? _reconcile;
    private readonly ILogger _logger;
    private readonly TimeProvider _time;
    private readonly SemaphoreSlim _writeGate = new(1, 1);
    private Entry _current;

    // The latest version the file is known to hold, written and read back
    // (or loaded). Written under _writeGate; read anywhere.
    private long _savedVersion;

    // The file exists but could not be read (a scanner or backup agent held it,
    // a permission, a cloud file not yet hydrated). Its contents are unknown,
    // so nothing may be written over it until a read succeeds: the defaults in
    // memory are a stand-in, not the user's document. Only set by the
    // constructor's load; once a read succeeds it stays false.
    private volatile bool _diskUnread;

    // The changes made while the file was unread, in order, to replay onto the
    // file's document once it reads. Guarded by _writeGate.
    private readonly List<Func<T, T>> _unwrittenChanges = [];

    public JsonDocumentFile(string path, JsonTypeInfo<T> typeInfo, Func<T> defaults, ILogger logger, TimeProvider time,
        bool quarantineCorrupt = true, Func<T, T, T?>? reconcile = null)
    {
        _path = Path.GetFullPath(path);
        _quarantineCorrupt = quarantineCorrupt;
        _typeInfo = typeInfo;
        _defaults = defaults;
        _reconcile = reconcile;
        _logger = logger;
        _time = time;
        var (value, unread) = Load();
        _current = new Entry(value, 0);
        _diskUnread = unread;
        _savedVersion = unread ? -1 : 0;
    }

    public bool TryReload() => !_diskUnread || UpdateWhileUnread(static value => value) is null;

    public T Current => Volatile.Read(ref _current).Value;

    /// <summary>Applies <paramref name="change"/> and persists; returns the value before and after.</summary>
    public (T Before, T After) Update(Func<T, T> change)
    {
        var committed = Commit(change);
        return (committed.Before, committed.After);
    }

    /// <summary>
    /// Like <see cref="Update"/>, also reporting whether the write succeeded.
    /// A failed write leaves the change in memory for the next save.
    /// </summary>
    public DocumentChange<T> Commit(Func<T, T> change)
    {
        ArgumentNullException.ThrowIfNull(change);
        if (_diskUnread && UpdateWhileUnread(change) is { } held)
        {
            return held;
        }
        Entry before, after;
        do
        {
            before = Volatile.Read(ref _current);
            var value = change(before.Value);
            if (ReferenceEquals(before.Value, value))
            {
                return new(before.Value, value, IsSaved(before.Version));
            }
            after = new Entry(value, before.Version + 1);
        }
        while (!ReferenceEquals(Interlocked.CompareExchange(ref _current, after, before), before));
        return new(before.Value, after.Value, Persist(after.Version));
    }

    /// <summary>Writes the document now unless the file already holds it.</summary>
    /// <returns>Whether the file holds the document now, read back as written.</returns>
    public bool Save() => TryReload() && Persist(Volatile.Read(ref _current).Version);

    public void Dispose() => _writeGate.Dispose();

    /// <summary>
    /// Reads the file again first. Still unreadable, the change applies in
    /// memory and is kept; readable now, every kept change is replayed onto
    /// what the file holds and the caller carries on as usual (null), so
    /// neither the user's document nor the changes made meanwhile are lost.
    /// </summary>
    private DocumentChange<T>? UpdateWhileUnread(Func<T, T> change)
    {
        _writeGate.Wait();
        try
        {
            if (!_diskUnread)
            {
                return null;
            }
            var (loaded, unread) = Load();
            var replayed = _unwrittenChanges.Count > 0;
            if (!unread && replayed)
            {
                foreach (var kept in _unwrittenChanges)
                {
                    loaded = kept(loaded);
                }
                if (_reconcile is not null)
                {
                    // A replay can skip a provisional row whose term was
                    // already on disk. Keep unresolved edits available.
                    var merged = _reconcile(loaded, Current);
                    unread = merged is null;
                    loaded = merged ?? loaded;
                }
            }
            if (unread)
            {
                var before = Volatile.Read(ref _current);
                var after = change(before.Value);
                if (ReferenceEquals(before.Value, after))
                {
                    return new(before.Value, after, false);
                }
                _unwrittenChanges.Add(change);
                Volatile.Write(ref _current, new Entry(after, before.Version + 1));
                _logger.DocumentWriteWithheld(Path.GetFileName(_path));
                return new(before.Value, after, false);
            }
            _unwrittenChanges.Clear();
            // The value goes in before the flag clears, so an update that sees
            // the flag clear works on the replayed document, never the stand-in.
            var reloaded = new Entry(loaded, Volatile.Read(ref _current).Version + 1);
            Volatile.Write(ref _current, reloaded);
            _diskUnread = false;
            if (replayed)
            {
                // The operation that reopened the file can itself be a no-op.
                PersistCurrent();
            }
            else
            {
                Volatile.Write(ref _savedVersion, reloaded.Version);
            }
            return null;
        }
        finally
        {
            _writeGate.Release();
        }
    }

    private bool IsSaved(long version) => Volatile.Read(ref _savedVersion) >= version;

    /// <summary>Writes the latest document unless one at or past <paramref name="version"/> is already on disk.</summary>
    private bool Persist(long version)
    {
        _writeGate.Wait();
        try
        {
            if (!IsSaved(version))
            {
                PersistCurrent();
            }
            return IsSaved(version);
        }
        finally
        {
            _writeGate.Release();
        }
    }

    private void PersistCurrent()
    {
        try
        {
            var latest = Volatile.Read(ref _current);
            var directory = Path.GetDirectoryName(_path);
            if (directory is not null)
            {
                Directory.CreateDirectory(directory);
            }
            var bytes = JsonSerializer.SerializeToUtf8Bytes(latest.Value, _typeInfo);
            AtomicFile.Write(_path, bytes);
            // A sync client or another writer can replace the file under us;
            // only what reads back counts as saved (Microsoft File.ReadAllBytes, 2026-12-30).
            if (!File.ReadAllBytes(_path).AsSpan().SequenceEqual(bytes))
            {
                throw new IOException("The file did not read back as written.");
            }
            Volatile.Write(ref _savedVersion, latest.Version);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // The new value stays in effect for this run; the next change tries the disk again.
            _logger.DocumentWriteFailed(Path.GetFileName(_path), e);
        }
    }

    /// <summary>The document on disk, or the defaults; Unread when the file is there but could not be read.</summary>
    private (T Value, bool Unread) Load()
    {
        byte[] bytes;
        try
        {
            bytes = File.ReadAllBytes(_path);
        }
        catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException)
        {
            // Only a genuinely new installation can start with defaults.
            return (_defaults(), _diskUnread && !_quarantineCorrupt);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            _logger.DocumentReadFailed(Path.GetFileName(_path), e);
            return (_defaults(), true);
        }
        try
        {
            return (JsonSerializer.Deserialize(bytes, _typeInfo) ?? throw new JsonException("Missing document."), false);
        }
        catch (JsonException e)
        {
            // Moving settings aside would make the next launch look like a fresh
            // install and silently authorize a different service.
            if (!_quarantineCorrupt)
            {
                _logger.DocumentReadFailed(Path.GetFileName(_path), e);
                return (_defaults(), true);
            }
            // Keep the undecodable file for the user (or a newer build) rather
            // than overwriting it with defaults on the next change.
            var quarantine = Path.ChangeExtension(_path,
                $"corrupt-{_time.GetUtcNow().ToUnixTimeSeconds().ToString(CultureInfo.InvariantCulture)}{Path.GetExtension(_path)}");
            try
            {
                File.Move(_path, quarantine, overwrite: true);
            }
            catch (Exception moveError) when (moveError is IOException or UnauthorizedAccessException)
            {
                // Not moved aside, so not ours to overwrite either.
                _logger.DocumentReadFailed(Path.GetFileName(_path), moveError);
                return (_defaults(), true);
            }
            _logger.DocumentQuarantined(Path.GetFileName(_path), Path.GetFileName(quarantine), e);
            return (_defaults(), false);
        }
    }
}

/// <summary>
/// Reads an enum by a stable string id and falls back instead of failing: a
/// value written by a newer build must not make the whole document unreadable.
/// </summary>
internal abstract class StableIdJsonConverter<TEnum> : JsonConverter<TEnum>
    where TEnum : struct, Enum
{
    private readonly Func<TEnum, string> _toId;
    private readonly TryParseId _tryParse;
    private readonly TEnum _fallback;

    protected StableIdJsonConverter(Func<TEnum, string> toId, TryParseId tryParse, TEnum fallback)
    {
        _toId = toId;
        _tryParse = tryParse;
        _fallback = fallback;
    }

    protected delegate bool TryParseId(string? id, out TEnum value);

    public override TEnum Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) =>
        reader.TokenType == JsonTokenType.String && _tryParse(reader.GetString(), out var value) ? value : _fallback;

    public override void Write(Utf8JsonWriter writer, TEnum value, JsonSerializerOptions options) =>
        writer.WriteStringValue(_toId(value));
}

// This value selects where audio goes. Reject missing or unsupported values
// (System.Text.Json required properties and converters, checked 2026-12-27).
internal sealed class TranscriptionProviderJsonConverter : JsonConverter<TranscriptionProvider>
{
    public override TranscriptionProvider Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) =>
        reader.TokenType == JsonTokenType.String && TranscriptionProviderInfo.TryParse(reader.GetString(), out var provider)
            ? provider : throw new JsonException("Unknown transcription service.");

    public override void Write(Utf8JsonWriter writer, TranscriptionProvider value, JsonSerializerOptions options) =>
        writer.WriteStringValue(value.StableId());
}

internal sealed class HotkeyKeyJsonConverter() : StableIdJsonConverter<Hotkey.HotkeyKey>(
    HotkeyKeyIds.StableId, HotkeyKeyIds.TryParse, Hotkey.HotkeyKeyPolicy.Default);

internal sealed class DictionarySourceJsonConverter() : StableIdJsonConverter<DictionarySource>(
    DictionarySourceIds.StableId, DictionarySourceIds.TryParse, DictionarySource.Manual);

internal sealed class GgufDeviceJsonConverter() : StableIdJsonConverter<GgufDevice>(
    GgufDeviceIds.StableId, GgufDeviceIds.TryParse, GgufDevice.Auto);

/// <summary>Stable names for where on-device models run, in settings.json.</summary>
internal static class GgufDeviceIds
{
    public static string StableId(GgufDevice device) => device switch
    {
        GgufDevice.Auto => "auto",
        GgufDevice.Gpu => "gpu",
        GgufDevice.Cpu => "cpu",
        _ => throw new ArgumentOutOfRangeException(nameof(device), device, null),
    };

    public static bool TryParse(string? id, out GgufDevice device)
    {
        foreach (var candidate in Enum.GetValues<GgufDevice>())
        {
            if (string.Equals(StableId(candidate), id, StringComparison.Ordinal))
            {
                device = candidate;
                return true;
            }
        }
        device = default;
        return false;
    }
}

/// <summary>Stable names for the hotkey choice in settings.json.</summary>
internal static class HotkeyKeyIds
{
    public static string StableId(Hotkey.HotkeyKey key) => key switch
    {
        Hotkey.HotkeyKey.RightControl => "rightControl",
        Hotkey.HotkeyKey.RightAlt => "rightAlt",
        Hotkey.HotkeyKey.LeftControl => "leftControl",
        Hotkey.HotkeyKey.LeftAlt => "leftAlt",
        Hotkey.HotkeyKey.ControlWin => "controlWin",
        Hotkey.HotkeyKey.ControlSpace => "controlSpace",
        Hotkey.HotkeyKey.AltSpace => "altSpace",
        _ => throw new ArgumentOutOfRangeException(nameof(key), key, null),
    };

    public static bool TryParse(string? id, out Hotkey.HotkeyKey key)
    {
        foreach (var candidate in Enum.GetValues<Hotkey.HotkeyKey>())
        {
            if (string.Equals(StableId(candidate), id, StringComparison.Ordinal))
            {
                key = candidate;
                return true;
            }
        }
        key = default;
        return false;
    }
}

/// <summary>The Settings category's log lines. File names and counts only.</summary>
internal static partial class SettingsLog
{
    [LoggerMessage(Level = LogLevel.Error, Message = "Could not write {File}; the change applies to this run only")]
    public static partial void DocumentWriteFailed(this ILogger logger, string file, Exception error);

    [LoggerMessage(Level = LogLevel.Error, Message = "Could not read {File}; using defaults for now and leaving the file as it is")]
    public static partial void DocumentReadFailed(this ILogger logger, string file, Exception error);

    [LoggerMessage(Level = LogLevel.Warning, Message = "{File} is still unreadable; not writing over it, so the change applies to this run only")]
    public static partial void DocumentWriteWithheld(this ILogger logger, string file);

    [LoggerMessage(Level = LogLevel.Error, Message = "{File} was unreadable; kept it as {Quarantine} and started from defaults")]
    public static partial void DocumentQuarantined(this ILogger logger, string file, string quarantine, Exception error);
}
