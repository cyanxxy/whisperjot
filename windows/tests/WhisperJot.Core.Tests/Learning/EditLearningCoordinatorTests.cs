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

using WhisperJot.Core.Learning;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Tests.History;

namespace WhisperJot.Core.Tests.Learning;

/// <summary>What the shared vector can't pin: storage across launches, and the Windows-only wiring.</summary>
public sealed class EditLearningCoordinatorTests : IDisposable
{
    private static readonly DateTimeOffset Now = DateTimeOffset.FromUnixTimeSeconds(1_780_000_000);
    private static readonly LearnedCorrection Swap = new("amar", "Ammaar", LearnedCorrectionKind.Spelling);

    private readonly TempLayout _temp = new();
    private readonly DictionaryStore _dictionary;
    private readonly LearningStore _evidence;
    private bool _enabled = true;

    public EditLearningCoordinatorTests()
    {
        _dictionary = new DictionaryStore(_temp.Layout);
        _evidence = new LearningStore(_temp.Layout);
    }

    public void Dispose()
    {
        _evidence.Dispose();
        _dictionary.Dispose();
        _temp.Dispose();
    }

    private EditLearningCoordinator Coordinator() => new(_dictionary, _evidence, () => _enabled);

    [Fact]
    public void One_fix_of_an_everyday_word_does_not_rewrite_it_from_then_on()
    {
        var coordinator = Coordinator();

        Assert.Null(coordinator.LearnFromFix("that will affect the plan", "that will effect the plan"));

        Assert.Empty(_dictionary.Entries); // no "affect" → "effect" rule from a single fix
    }

    [Fact]
    public void The_same_everyday_fix_twice_is_learned()
    {
        var coordinator = Coordinator();
        Assert.Null(coordinator.LearnFromFix("deploy to kubernetis today", "deploy to kubernetes today"));

        var learned = Assert.IsType<LearnedWords>(coordinator.LearnFromFix("ask kubernetis about it", "ask kubernetes about it"));

        Assert.Equal("kubernetes", learned.Headline);
        Assert.Equal("kubernetis", Assert.Single(_dictionary.Entries).Misspelling);
    }

    [Fact]
    public void A_misspelled_name_is_still_learned_from_one_fix()
    {
        var learned = Assert.IsType<LearnedWords>(Coordinator().LearnFromFix("ask Mansur today", "ask Mansour today"));
        Assert.Equal("Mansour", learned.Headline);
    }

    [Fact]
    public void PendingEvidenceSurvivesARelaunch()
    {
        Assert.Empty(_evidence.Record([Swap], Now));
        using var reopened = new LearningStore(_temp.Layout);
        Assert.Equal([Swap], reopened.Record([Swap], Now.AddMinutes(1)));
    }

    [Fact]
    public void Undo_keeps_a_new_word_that_the_user_has_since_edited()
    {
        var coordinator = Coordinator();
        var learned = Assert.IsType<LearnedWords>(coordinator.LearnFromFix("ask Mansur today", "ask Mansour today"));
        Assert.True(_dictionary.Update(Assert.Single(learned.Entries).Id, "Mansour", "Mansoor"));
        Assert.Empty(coordinator.Undo(learned).Entries);
        Assert.Equal("Mansoor", Assert.Single(_dictionary.Entries).Misspelling);
    }

    [Fact]
    public void AnUndoSurvivesARelaunch()
    {
        _evidence.Decline("Ammaar");
        using var reopened = new LearningStore(_temp.Layout);
        Assert.Empty(reopened.RecordExplicit([Swap]));
    }

    [Fact]
    public void ResetForgetsPendingAndDeclined()
    {
        _evidence.Record([Swap], Now);
        _evidence.Decline("Kubernetes");
        _evidence.Reset();
        using var reopened = new LearningStore(_temp.Layout);
        var evidence = reopened.Load();
        Assert.Empty(evidence.Pending);
        Assert.Empty(evidence.Declined);
    }

    [Fact]
    public void NothingIsLearnedWhileTheSettingIsOff()
    {
        _enabled = false;
        Assert.Null(Coordinator().LearnFromFix("ask Mansur today", "ask Mansour today"));
        Assert.Empty(_dictionary.Entries);
    }

    /// <summary>Removing a learned word in the Dictionary is an undo too.</summary>
    [Fact]
    public void ForgettingALearnedWordKeepsItFromComingBack()
    {
        var coordinator = Coordinator();
        var learned = Assert.IsType<LearnedWords>(coordinator.LearnFromFix("ask Mansur today", "ask Mansour today"));
        Assert.True(coordinator.Forget(learned.Entries[0].Id));
        Assert.Empty(_dictionary.Entries);
        Assert.Null(coordinator.LearnFromFix("ask Mansur today", "ask Mansour today"));
    }

    [Fact]
    public void ForgetLeavesTheUsersOwnWords()
    {
        _dictionary.Add("Mansour");
        Assert.False(Coordinator().Forget(_dictionary.Entries[0].Id));
        Assert.Single(_dictionary.Entries);
    }

    [Fact]
    public void Spelling_fix_does_not_overwrite_an_existing_misspelling()
    {
        _dictionary.Add("Mansour", "Mansoor");
        Assert.Null(Coordinator().LearnFromFix("ask Mansur about the release", "ask Mansour about the release"));
        Assert.Equal("Mansoor", Assert.Single(_dictionary.Entries).Misspelling);
    }

    [Fact]
    public void Combined_casing_and_spelling_fix_on_existing_entry_undoes_both()
    {
        _dictionary.Add("Kubernetes", enforceCasing: false);
        var coordinator = Coordinator();
        var learned = Assert.IsType<LearnedWords>(coordinator.LearnFromFix(
            "deploy kubernetes and cooper netties cluster",
            "deploy Kubernetes and Kubernetes cluster"));

        var entry = Assert.Single(_dictionary.Entries);
        Assert.Single(learned.Entries);
        Assert.Contains(entry.Id, learned.CasingTurnedOn);
        Assert.Contains(entry.Id, learned.MisspellingAdded);
        Assert.True(entry.EnforcesCasing);
        Assert.Equal("cooper netties", entry.Misspelling);

        coordinator.Undo(learned);
        var reverted = Assert.Single(_dictionary.Entries);
        Assert.Equal(DictionarySource.Manual, reverted.Source);
        Assert.False(reverted.EnforcesCasing);
        Assert.Null(reverted.Misspelling);
    }

    [Fact]
    public void A_second_fix_keeps_the_first_ones_undo()
    {
        _dictionary.Add("Kubernetes", enforceCasing: false);
        var coordinator = Coordinator();
        var first = Assert.IsType<LearnedWords>(coordinator.LearnFromFix("ask Mansur today", "ask Mansour today"));
        var second = Assert.IsType<LearnedWords>(coordinator.LearnFromFix("deploy kubernetes today", "deploy Kubernetes today"));

        var both = first.Merging(second);
        Assert.Equal("Mansour", both.Headline);
        coordinator.Undo(both);

        var left = Assert.Single(_dictionary.Entries); // the learned word goes, the user's own stays
        Assert.Equal("Kubernetes", left.Term);
        Assert.False(left.EnforcesCasing);
    }

    [Fact]
    public void A_word_one_batch_added_is_removed_by_undo_even_if_the_next_only_updated_it()
    {
        Assert.True(_dictionary.Add("Placeholder"));
        var entry = _dictionary.Entries[0] with { Term = "Kubernetes", Source = DictionarySource.Auto };
        _dictionary.Save([entry]);
        var added = new LearnedWords([entry], new HashSet<Guid>(), new HashSet<Guid>());
        var updated = new LearnedWords([entry], new HashSet<Guid> { entry.Id }, new HashSet<Guid> { entry.Id });

        Coordinator().Undo(added.Merging(updated));

        Assert.Empty(_dictionary.Entries);
    }

    [Fact]
    public void An_undo_tells_an_open_dictionary_about_the_skipped_word()
    {
        var coordinator = Coordinator();
        var learned = Assert.IsType<LearnedWords>(coordinator.LearnFromFix("ask Mansur today", "ask Mansour today"));
        var heard = 0;
        _evidence.Changed += (_, _) => heard++;

        coordinator.Undo(learned);

        Assert.Equal(1, heard);
        Assert.Equal(["mansour"], _evidence.Load().Declined);
    }

    [Fact]
    public void Allow_and_AllowAll_re_enable_previously_declined_terms()
    {
        _evidence.Decline("Kubernetes");
        _evidence.Decline("Ammaar");
        Assert.True(_evidence.Load().IsDeclined("Kubernetes"));

        _evidence.Allow("kubernetes");
        Assert.False(_evidence.Load().IsDeclined("Kubernetes"));
        Assert.True(_evidence.Load().IsDeclined("Ammaar"));

        _evidence.AllowAll();
        Assert.Empty(_evidence.Load().Declined);
    }
}
