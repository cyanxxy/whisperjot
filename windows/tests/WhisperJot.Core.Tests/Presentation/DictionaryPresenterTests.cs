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

using WhisperJot.Core.Presentation;
using WhisperJot.Core.Settings;

namespace WhisperJot.Core.Tests.Presentation;

public sealed class DictionaryPresenterTests
{
    private static List<DictionaryEntry> Entries(int count, DictionarySource source = DictionarySource.Manual) =>
        [.. Enumerable.Range(0, count).Select(i =>
            new DictionaryEntry(Guid.NewGuid(), $"term{i}", null, Starred: false, DateTimeOffset.UnixEpoch, source))];

    [Fact]
    public void The_caps_are_said_only_once_they_bite()
    {
        Assert.Equal("100 words", DictionaryPresenter.Summary(Entries(100)));
        Assert.Null(DictionaryPresenter.Help(Entries(100)));
        Assert.Equal("101 words · top 100 bias recognition", DictionaryPresenter.Summary(Entries(101)));
        Assert.Equal("200 words · top 100 bias recognition · learned words full (200/200)",
            DictionaryPresenter.Summary(Entries(200, DictionarySource.Auto)));
    }

    [Fact]
    public void A_heard_as_form_that_was_dropped_is_said_to_be()
    {
        var saved = Entries(1)[0];
        Assert.Equal("Added \"term0\" — ignored invalid \"heard as\" spelling", DictionaryPresenter.Stored("Added", saved, "term0"));
        Assert.Equal("Added \"term0\"", DictionaryPresenter.Stored("Added", saved, "  "));
        Assert.Equal("Added \"term0\"", DictionaryPresenter.Stored("Added", saved with { Misspelling = "turm" }, "turm"));
    }

    /// <summary>Length is counted as the store counts it: 60 emoji fit, 61 letters do not.</summary>
    [Fact]
    public void A_refusal_gives_the_stores_own_reason()
    {
        Assert.Equal("Already in your Dictionary", DictionaryPresenter.Refused(string.Concat(Enumerable.Repeat("👩‍💻", 60))));
        Assert.StartsWith("Terms can be at most", DictionaryPresenter.Refused(new string('a', 61)), StringComparison.Ordinal);
        Assert.StartsWith("Type a word", DictionaryPresenter.Refused("  "), StringComparison.Ordinal);
    }
}
