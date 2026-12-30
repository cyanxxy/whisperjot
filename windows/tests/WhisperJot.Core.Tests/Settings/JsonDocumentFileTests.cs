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

using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Tests.History;

namespace WhisperJot.Core.Tests.Settings;

public sealed class JsonDocumentFileTests
{
    [Fact]
    public void A_refused_commit_stays_dirty_until_replay_and_read_back_succeed()
    {
        using var temp = new TempLayout();
        var path = Path.Combine(temp.Layout.Root, "dictionary.json");
        var time = new FakeTimeProvider();
        using (var seed = new DictionaryStore(temp.Layout, time))
        {
            Assert.True(seed.Add("Existing"));
        }
        var entry = new DictionaryEntry(Guid.NewGuid(), "New", null, false, time.GetUtcNow());
        JsonDocumentFile<DictionaryDocument> file;
        using (Unreadable.Hold(path))
        {
            file = new JsonDocumentFile<DictionaryDocument>(path, SettingsJsonContext.Default.DictionaryDocument,
                static () => new DictionaryDocument(), NullLogger.Instance, time);
            var held = file.Commit(document => document with { Entries = [.. document.Entries, entry] });
            Assert.False(held.Saved);
            Assert.Equal(entry, Assert.Single(held.After.Entries));
        }
        using (file)
        {
            Directory.CreateDirectory(path + ".tmp");
            var blocked = file.Commit(static document => document);
            Assert.False(blocked.Saved);
            Assert.Equal(["Existing", "New"], blocked.After.Entries.Select(e => e.Term));
            Directory.Delete(path + ".tmp");
            Assert.True(file.Save());
            Assert.True(file.Commit(static document => document).Saved);
        }
        using var reopened = new DictionaryStore(temp.Layout, time);
        Assert.Equal("Existing", reopened.Entries[0].Term);
        Assert.Equal(entry, reopened.Entries[1]);
    }
}
