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
using WhisperJot.Core.Presentation;
using WhisperJot.Core.Settings;

namespace WhisperJot.Core.Tests.Presentation;

public sealed class LearnedNoticeTests
{
    private static DictionaryEntry Entry(string term) =>
        new(Guid.NewGuid(), term, null, Starred: false, DateTimeOffset.UnixEpoch);

    /// <summary>An undo that left the user's own word in place must not say it was removed.</summary>
    [Theory]
    [InlineData(false, false, "Removed ‘gRPC’ from your dictionary")]
    [InlineData(true, false, "Turned off casing for ‘gRPC’")]
    [InlineData(false, true, "Removed learned spelling rule for ‘gRPC’")]
    [InlineData(true, true, "Reverted learned changes to ‘gRPC’")]
    public void The_undo_says_what_it_did(bool casing, bool misspelling, string expected)
    {
        var entry = Entry("gRPC");
        HashSet<Guid> Only(bool include) => include ? [entry.Id] : [];
        Assert.Equal(expected, LearnedNotice.Undone(new LearnedWords([entry], Only(casing), Only(misspelling))));
    }

    [Fact]
    public void A_skipped_undo_claims_no_removal() =>
        Assert.Equal("No learned changes left to undo", LearnedNotice.Undone(new LearnedWords([], new HashSet<Guid>(), new HashSet<Guid>())));

    [Fact]
    public void A_batch_that_updated_any_word_in_place_does_not_claim_they_were_all_removed()
    {
        var (added, updated) = (Entry("Mansour"), Entry("gRPC"));
        Assert.Equal("Undid 2 learned dictionary updates",
            LearnedNotice.Undone(new LearnedWords([added, updated], new HashSet<Guid> { updated.Id }, new HashSet<Guid>())));
    }
}
