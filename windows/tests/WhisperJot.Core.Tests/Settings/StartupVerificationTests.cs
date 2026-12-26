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

using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Tests.History;
using WhisperJot.Core.Tests.Session;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Settings;

public sealed class StartupVerificationTests
{
    [Fact]
    public void Reopened_settings_route_new_audio_only_to_the_saved_provider() => CheckRouting(false);

    [Fact(Explicit = true)]
    public void An_unreadable_settings_file_does_not_authorize_a_different_provider() => CheckRouting(true);

    private static void CheckRouting(bool unreadable)
    {
        using var temp = new TempLayout();
        var time = new FakeTimeProvider();
        var path = Path.Combine(temp.Layout.Root, "settings.json");
        var violations = new List<string>();
        var providers = Enum.GetValues<TranscriptionProvider>();
        foreach (var selected in providers)
        {
            using (var first = new SettingsStore(temp.Layout, time))
            {
                first.Update(s => s with { TranscriptionProvider = selected, HasCompletedOnboarding = true });
            }
            // The same callback used by WhisperJotServices.Create. Remove the
            // file hold before the press, without editing any preferences.
            SettingsStore store;
            using (unreadable ? Unreadable.Hold(path) : null)
            {
                store = new SettingsStore(temp.Layout, time);
            }
            using (store)
            {
                var endpoints = providers.ToDictionary(p => p, _ => new ScriptedTranscription());
                var router = new RoutingTranscriptionService(endpoints[TranscriptionProvider.Gemini],
                    endpoints.Where(pair => pair.Key != TranscriptionProvider.Gemini)
                        .ToDictionary(pair => pair.Key, pair => (ITranscriptionService)pair.Value));
                using var h = new CoordinatorHarness(transcriptionOverride: router,
                    currentProvider: () => store.Current.TranscriptionProvider);
                h.Handle(HotkeyIntent.Begin);
                h.Pump();
                h.Handle(HotkeyIntent.Finalize);
                h.Settle();
                var called = endpoints.Where(pair => pair.Value.CallCount > 0).Select(pair => pair.Key).ToList();
                if (called.Any(p => p != selected))
                {
                    violations.Add($"saved {selected}, received by {string.Join(", ", called)}");
                }
                if (!unreadable)
                {
                    Assert.Equal(1, endpoints[selected].CallCount);
                    Assert.Equal(selected.StableId(), h.Updates[^1].Provider);
                }
            }
            using var reopened = new SettingsStore(temp.Layout, time);
            Assert.Equal(selected, reopened.Current.TranscriptionProvider);
        }
        Assert.True(violations.Count == 0, string.Join(Environment.NewLine, violations));
    }

    [Theory(Explicit = true)]
    [InlineData("add")]
    [InlineData("edit")]
    [InlineData("star")]
    [InlineData("duplicate")]
    public void Deferred_dictionary_changes_keep_their_ids_and_persist_when_reads_resume(string operation)
    {
        using var temp = new TempLayout();
        var time = new FakeTimeProvider();
        using (var seed = new DictionaryStore(temp.Layout, time))
        {
            Assert.True(seed.Add("Existing"));
        }
        DictionaryStore? store = null;
        try
        {
            Guid id;
            using (Unreadable.Hold(Path.Combine(temp.Layout.Root, "dictionary.json")))
            {
                store = new DictionaryStore(temp.Layout, time);
                Assert.True(store.Add("New"));
                id = Assert.Single(store.Entries).Id;
            }
            switch (operation)
            {
                case "add": Assert.True(store.Add("Another")); break;
                case "edit": store.Update(id, "Edited", null); break;
                case "star": store.ToggleStar(id); break;
                case "duplicate": Assert.False(store.Add("Existing")); break;
                default: throw new InvalidOperationException();
            }
            using var reopened = new DictionaryStore(temp.Layout, time);
            var term = operation == "edit" ? "Edited" : "New";
            Assert.Contains(reopened.Entries, e => e.Term == "Existing");
            var visible = store.Entries.SingleOrDefault(e => e.Id == id);
            var saved = reopened.Entries.SingleOrDefault(e => e.Id == id);
            Assert.True(visible?.Term == term && saved?.Term == term && saved.Starred == (operation == "star"),
                $"{operation}, original ID still visible={visible is not null}, " +
                $"on disk=[{string.Join(", ", reopened.Entries.Select(e => e.Term))}]");
        }
        finally
        {
            store?.Dispose();
        }
    }

    [Fact]
    public void Held_setting_changes_replay_in_order_without_changing_the_provider()
    {
        // Three writes on two switches, followed by a real
        // change to a third field after the file becomes readable.
        using var temp = new TempLayout();
        var clock = new FakeTimeProvider();
        var path = Path.Combine(temp.Layout.Root, "settings.json");
        for (var code = 0; code < 64; code++)
        {
            var sounds = false;
            var learn = false;
            using (var seed = new SettingsStore(temp.Layout, clock))
            {
                seed.Update(_ => new SettingsSnapshot
                {
                    TranscriptionProvider = TranscriptionProvider.Parakeet,
                    SoundsEnabled = sounds,
                    LearnFromEdits = learn,
                });
            }
            SettingsStore store;
            using (Unreadable.Hold(path))
            {
                store = new SettingsStore(temp.Layout, clock);
                for (var i = 0; i < 3; i++)
                {
                    var action = (code >> (2 * i)) & 3;
                    var value = (action & 1) != 0;
                    if (action < 2)
                    {
                        sounds = value;
                        store.Update(s => s with { SoundsEnabled = value });
                    }
                    else
                    {
                        learn = value;
                        store.Update(s => s with { LearnFromEdits = value });
                    }
                }
            }
            using (store)
            {
                store.Update(s => s with { AudioRetentionDays = 30 });
            }
            using var reopened = new SettingsStore(temp.Layout, clock);
            Assert.Equal(sounds, reopened.Current.SoundsEnabled);
            Assert.Equal(learn, reopened.Current.LearnFromEdits);
            Assert.Equal(30, reopened.Current.AudioRetentionDays);
            Assert.Equal(TranscriptionProvider.Parakeet, reopened.Current.TranscriptionProvider);
        }
    }
}
