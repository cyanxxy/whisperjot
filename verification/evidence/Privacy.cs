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
using WhisperJot.Core.History;
using WhisperJot.Core.Learning;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Tests.History;
using WhisperJot.Core.Tests.Settings;

namespace WhisperJot.App.Pages;

// Keep the production confirmation and decision, replacing only the
// rendering, confirmation response and idle coordinator.
internal sealed partial class Privacy(HistoryStore history, LearningStore evidence, bool accept)
{
    internal enum InfoBarSeverity { Warning, Success }
    private Privacy _services => this;
    private Privacy Dialogs => this;
    private Privacy Coordinator => this;
    private HistoryStore History => history;
    private LearningStore LearningEvidence => evidence;
    private string? ActiveSessionFolder => null;
    private object XamlRoot { get; } = new();
    public bool Cleared { get; private set; }
    public (string Message, InfoBarSeverity Severity)? Notice { get; private set; }
    private void ClearLastResult() => Cleared = true;
    private void Say(string text, InfoBarSeverity severity) => Notice = (text, severity);
    private Task<bool> ConfirmAsync(object root, string title, string message, string action) => Task.FromResult(accept);
}

public sealed class EvidenceWipeTests
{
    [Theory]
    [InlineData("decline-dialog")]
    [InlineData("normal")]
    [InlineData("read-restored")]
    [InlineData("unreadable")]
    [InlineData("unreadable-replay")]
    [InlineData("unwritable")]
    [InlineData("unwritable-replay")]
    public async Task History_deletion_clears_the_evidence_on_disk(string mode)
    {
        var problems = new List<string>();
        for (int mask = 0; mask < 4; mask++)
        {
            using var temp = new TempLayout();
            var history = new HistoryStore(temp.Layout);
            var clock = DateTimeOffset.FromUnixTimeSeconds(1_780_000_000);
            var record = new SessionMeta
            {
                Id = Guid.NewGuid(), StartedAt = clock, Status = SessionStatus.Inserted,
                RawTranscript = "old", CleanedTranscript = "old",
            };
            Assert.True(history.Persist(record, temp.Layout.MakeSessionFolder(record.Id, clock)));
            using var dictionary = new DictionaryStore(temp.Layout);
            Assert.True(dictionary.Add("Kept"));
            var word = new LearnedCorrection("kubernetis", "kubernetes", LearnedCorrectionKind.Spelling);
            bool pending = (mask & 1) != 0, declined = (mask & 2) != 0;
            using (var seed = new LearningStore(temp.Layout))
            {
                if (pending) { seed.Record([word], clock); }
                if (declined) { seed.Decline("Skipped"); }
            }

            string path = Path.Combine(temp.Layout.Root, "learning.json");
            bool unreadable = mode.StartsWith("unreadable", StringComparison.Ordinal);
            bool unwritable = mode.StartsWith("unwritable", StringComparison.Ordinal);
            bool confirm = mode != "decline-dialog";
            bool laterWrite = mode.EndsWith("-replay", StringComparison.Ordinal);
            string staging = path + ".tmp";
            if (unwritable) { Directory.CreateDirectory(staging); }
            // Hold only the synthetic file, through the initial read or
            // through the reset, depending on the simulated failure.
            LearningStore store;
            Privacy page;
            using (unreadable && mask != 0 ? Unreadable.Hold(path) : null)
            {
                using (mode == "read-restored" && mask != 0 ? Unreadable.Hold(path) : null)
                {
                    store = new LearningStore(temp.Layout);
                }
                page = new Privacy(history, store, confirm);
                await page.WipeAsync();
            }
            using (store)
            {
                Assert.Equal(confirm, page.Cleared);
                Assert.Equal(confirm, history.Records().Count == 0);
                if (confirm)
                {
                    Assert.Empty(store.Load().Pending);
                    Assert.Empty(store.Load().Declined);
                }
                else
                {
                    Assert.Null(page.Notice);
                }
                if (unwritable) { Directory.Delete(staging); }
                if (laterWrite) { store.Decline("Later"); }
            }
            using var savedDictionary = new DictionaryStore(temp.Layout);
            Assert.Equal("Kept", Assert.Single(savedDictionary.Entries).Term);
            using var reopened = new LearningStore(temp.Layout);
            var state = reopened.Load();
            bool hasPending = state.Pending.Any(entry => entry.Correction == word);
            bool hasDeclined = state.IsDeclined("Skipped");
            if (!confirm)
            {
                Assert.Equal(pending, hasPending);
                Assert.Equal(declined, hasDeclined);
                continue;
            }
            Assert.Equal(laterWrite, state.IsDeclined("Later"));
            Assert.NotNull(page.Notice);
            bool failed = unwritable || (unreadable && mask != 0);
            Assert.Equal(failed ? Privacy.InfoBarSeverity.Warning : Privacy.InfoBarSeverity.Success, page.Notice.Value.Severity);
            Assert.Equal(failed && !laterWrite && pending, hasPending);
            Assert.Equal(failed && !laterWrite && declined, hasDeclined);
            var learning = new EditLearningCoordinator(savedDictionary, reopened, () => true,
                time: new FakeTimeProvider(clock.AddMinutes(1)));
            var learned = learning.LearnFromFix("ask kubernetis today", "ask kubernetes today");
            Assert.Equal(hasPending, learned is not null);
            if (page.Notice.Value.Severity == Privacy.InfoBarSeverity.Success && (hasPending || hasDeclined))
            {
                problems.Add($"mask={mask} notice={page.Notice.Value.Message} learned={learned?.Headline} declined={hasDeclined}");
            }
        }
        Assert.True(problems.Count == 0, $"mode={mode}: {string.Join(" | ", problems)}");
    }
}
