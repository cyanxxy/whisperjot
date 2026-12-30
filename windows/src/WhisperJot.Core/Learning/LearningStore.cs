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
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Text;

namespace WhisperJot.Core.Learning;

/// <summary>A correction seen but not yet learned.</summary>
/// <param name="Correction">The correction.</param>
/// <param name="Count">How many times it was seen.</param>
/// <param name="LastSeen">When it was last seen.</param>
public sealed record PendingCorrection(LearnedCorrection Correction, int Count, DateTimeOffset LastSeen);

/// <summary>
/// Corrections seen but not yet learned, plus terms the user has undone. Holds
/// only the corrected words themselves, never the text around them, and never
/// leaves this PC. A working copy: <see cref="LearningStore"/> persists it.
/// </summary>
public sealed class LearningEvidence
{
    /// <summary>Bounded so a long-lived install can't grow it without limit.</summary>
    public const int MaxPending = 200;

    /// <summary>A one-off from a month ago is not repeated evidence.</summary>
    public static readonly TimeSpan MaxAge = TimeSpan.FromDays(30);

    private readonly List<PendingCorrection> _pending;
    private readonly List<string> _declined;

    /// <summary>Empty evidence.</summary>
    public LearningEvidence()
        : this([], [])
    {
    }

    internal LearningEvidence(IEnumerable<PendingCorrection> pending, IEnumerable<string> declined)
    {
        _pending = [.. pending];
        // Older files may hold the same refusal in more than one normalization form.
        _declined = [.. declined.Select(TextElements.Folded).Reverse().Distinct(StringComparer.Ordinal).Reverse()];
    }

    /// <summary>Sightings not yet learned.</summary>
    public IReadOnlyList<PendingCorrection> Pending => _pending;

    /// <summary>Refusals persist until Allow, AllowAll or Reset, regardless of the pending limit.</summary>
    public IReadOnlyList<string> Declined => _declined;

    /// <summary>Whether the user undid <paramref name="term"/>.</summary>
    public bool IsDeclined(string term)
    {
        ArgumentNullException.ThrowIfNull(term);
        return _declined.Contains(TextElements.Folded(term));
    }

    /// <summary>Forget every pending sighting of <paramref name="term"/> and never learn it again.</summary>
    public void Decline(string term)
    {
        ArgumentNullException.ThrowIfNull(term);
        var folded = TextElements.Folded(term);
        _pending.RemoveAll(p => string.Equals(TextElements.Folded(p.Correction.Right), folded, StringComparison.Ordinal));
        _declined.Remove(folded);
        _declined.Add(folded);
    }

    /// <summary>Re-allows a previously undone <paramref name="term"/> so auto-learn can learn it again.</summary>
    public void Allow(string term)
    {
        ArgumentNullException.ThrowIfNull(term);
        _declined.Remove(TextElements.Folded(term));
    }

    /// <summary>Re-allows all previously undone terms.</summary>
    public void AllowAll() => _declined.Clear();

    internal int Bump(LearnedCorrection correction, DateTimeOffset now)
    {
        var index = _pending.FindIndex(p => p.Correction.EvidenceKey == correction.EvidenceKey);
        if (index < 0)
        {
            _pending.Add(new PendingCorrection(correction, 1, now));
            return 1;
        }
        _pending[index] = _pending[index] with { Count = _pending[index].Count + 1, LastSeen = now };
        return _pending[index].Count;
    }

    internal void Clear(LearnedCorrection correction) =>
        _pending.RemoveAll(p => p.Correction.EvidenceKey == correction.EvidenceKey);

    internal void Expire(DateTimeOffset now) => _pending.RemoveAll(p => now - p.LastSeen > MaxAge);

    internal void Cap()
    {
        if (_pending.Count <= MaxPending)
        {
            return;
        }
        var kept = _pending.OrderBy(p => p.LastSeen).Skip(_pending.Count - MaxPending).ToList();
        _pending.Clear();
        _pending.AddRange(kept);
    }
}

/// <summary>The on-disk shape of learning.json.</summary>
internal sealed record LearningDocument
{
    public IReadOnlyList<PendingCorrection> Pending { get; init; } = [];

    public IReadOnlyList<string> Declined { get; init; } = [];
}

/// <summary>
/// <see cref="LearningEvidence"/> persisted as learning.json next to the
/// Dictionary it feeds, because the spelling rule needs two sightings and those
/// can be days apart. Thread-safe.
/// </summary>
public sealed class LearningStore : IDisposable
{
    private readonly JsonDocumentFile<LearningDocument> _file;

    /// <summary>Loads the evidence from <paramref name="layout"/>'s data folder (empty when absent).</summary>
    public LearningStore(FileLayout layout, TimeProvider? time = null, ILogger<LearningStore>? logger = null)
    {
        ArgumentNullException.ThrowIfNull(layout);
        _file = new JsonDocumentFile<LearningDocument>(
            Path.Combine(layout.Root, "learning.json"),
            SettingsJsonContext.Default.LearningDocument,
            static () => new LearningDocument(),
            (ILogger?)logger ?? NullLogger.Instance,
            time ?? TimeProvider.System);
    }

    /// <summary>
    /// Raised after every change, on the thread that made it: an undo from
    /// History adds a skipped word an open Dictionary window must show.
    /// </summary>
    public event EventHandler? Changed;

    /// <summary>A copy of the evidence as stored now.</summary>
    public LearningEvidence Load() => FromDocument(_file.Current);

    /// <summary>Accumulates and persists in one step; returns what crossed its threshold.</summary>
    public IReadOnlyList<LearnedCorrection> Record(IReadOnlyCollection<LearnedCorrection> corrections, DateTimeOffset now)
    {
        ArgumentNullException.ThrowIfNull(corrections);
        // Never learn against an empty stand-in. The unread file may contain a refusal.
        return corrections.Count == 0 || !_file.TryReload() ? []
            : Change(evidence => EditLearner.Accumulate(corrections, evidence, now)).Result;
    }

    /// <summary>A fix made in History: accepted at once, never against an undo.</summary>
    public IReadOnlyList<LearnedCorrection> RecordExplicit(IReadOnlyCollection<LearnedCorrection> corrections)
    {
        ArgumentNullException.ThrowIfNull(corrections);
        return corrections.Count == 0 || !_file.TryReload() ? []
            : Change(evidence => EditLearner.AcceptExplicit(corrections, evidence)).Result;
    }

    /// <summary>Never learn <paramref name="term"/> again. True when saved to disk.</summary>
    public bool Decline(string term)
    {
        ArgumentNullException.ThrowIfNull(term);
        return Change(evidence => evidence.Decline(term));
    }

    /// <summary>Re-allows a previously undone <paramref name="term"/>. True when saved to disk.</summary>
    public bool Allow(string term)
    {
        ArgumentNullException.ThrowIfNull(term);
        return Change(evidence => evidence.Allow(term));
    }

    /// <summary>Clears the never-learn-again list while keeping pending sightings. True when saved to disk.</summary>
    public bool AllowAll() => Change(static evidence => evidence.AllowAll());

    /// <summary>Wipes pending evidence and the undo list. True when saved to disk.</summary>
    public bool Reset() =>
        // Even an empty stand-in needs a reset queued for replay after a refused read.
        Update(static _ => new LearningDocument());

    /// <inheritdoc />
    public void Dispose() => _file.Dispose();

    /// <summary>
    /// Runs <paramref name="change"/> on a fresh copy of the evidence and stores
    /// the result; a concurrent writer makes it run again on the newer copy.
    /// </summary>
    private (TResult Result, bool Saved) Change<TResult>(Func<LearningEvidence, TResult> change)
    {
        TResult result = default!;
        var saved = Update(document =>
        {
            var evidence = FromDocument(document);
            result = change(evidence);
            return new LearningDocument { Pending = [.. evidence.Pending], Declined = [.. evidence.Declined] };
        });
        return (result, saved);
    }

    private bool Change(Action<LearningEvidence> change) => Change(evidence =>
    {
        change(evidence);
        return true;
    }).Saved;

    private bool Update(Func<LearningDocument, LearningDocument> change)
    {
        var result = _file.Commit(change);
        if (!ReferenceEquals(result.Before, result.After))
        {
            Changed?.Invoke(this, EventArgs.Empty);
        }
        return result.Saved;
    }

    private static LearningEvidence FromDocument(LearningDocument document) => new(document.Pending ?? [], document.Declined ?? []);
}

/// <summary>Stable names for <see cref="LearnedCorrectionKind"/> in learning.json.</summary>
internal static class LearnedCorrectionKindIds
{
    public static string StableId(LearnedCorrectionKind kind) => kind switch
    {
        LearnedCorrectionKind.Casing => "casing",
        LearnedCorrectionKind.Spelling => "spelling",
        _ => throw new ArgumentOutOfRangeException(nameof(kind), kind, null),
    };

    public static bool TryParse(string? id, out LearnedCorrectionKind kind)
    {
        foreach (var candidate in Enum.GetValues<LearnedCorrectionKind>())
        {
            if (string.Equals(StableId(candidate), id, StringComparison.Ordinal))
            {
                kind = candidate;
                return true;
            }
        }
        kind = default;
        return false;
    }
}

/// <summary>An unknown kind reads as spelling, the one that needs more evidence.</summary>
internal sealed class LearnedCorrectionKindJsonConverter() : StableIdJsonConverter<LearnedCorrectionKind>(
    LearnedCorrectionKindIds.StableId, LearnedCorrectionKindIds.TryParse, LearnedCorrectionKind.Spelling);
