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

using System.Collections.ObjectModel;
using WhisperJot.Core.Presentation;

namespace WhisperJot.Core.Tests.Presentation;

public sealed class RowSyncTests
{
    private sealed record Row(string Id, string Text);

    private static (List<string> Ids, int Changes) Sync(ObservableCollection<Row> rows, params Row[] target)
    {
        var changes = 0;
        rows.CollectionChanged += (_, _) => changes++;
        RowSync.Apply(rows, target, row => row.Id, (a, b) => a == b);
        Assert.Equal(target, rows);
        return ([.. rows.Select(row => row.Id)], changes);
    }

    private static ObservableCollection<Row> Rows(params string[] ids) => [.. ids.Select(id => new Row(id, id))];

    private static Row Same(string id) => new(id, id);

    [Fact]
    public void A_list_that_did_not_change_is_left_alone()
    {
        Assert.Equal(0, Sync(Rows("a", "b"), Same("a"), Same("b")).Changes);
    }

    [Fact]
    public void Deleting_one_row_touches_only_that_row()
    {
        Assert.Equal(1, Sync(Rows("a", "b", "c"), Same("a"), Same("c")).Changes);
    }

    [Fact]
    public void A_new_dictation_is_one_insert_at_the_top()
    {
        Assert.Equal(1, Sync(Rows("a", "b"), Same("new"), Same("a"), Same("b")).Changes);
    }

    [Fact]
    public void A_row_whose_text_changed_is_replaced_in_place()
    {
        Assert.Equal(1, Sync(Rows("a", "b"), Same("a"), new Row("b", "fixed")).Changes);
    }

    [Fact]
    public void A_starred_word_moves_to_the_top()
    {
        Assert.Equal(1, Sync(Rows("a", "b", "c"), Same("c"), Same("a"), Same("b")).Changes);
    }

    [Fact]
    public void An_unstarred_word_moves_down_in_one_step()
    {
        Assert.Equal(1, Sync(Rows("a", "b", "c", "d"), Same("b"), Same("c"), Same("d"), Same("a")).Changes);
    }

    [Fact]
    public void Any_order_is_reached_from_any_other()
    {
        string[] ids = ["a", "b", "c", "d", "e"];
        var random = new Random(7);
        for (var i = 0; i < 200; i++)
        {
            var from = ids.OrderBy(_ => random.Next()).Take(random.Next(6)).ToArray();
            var to = ids.OrderBy(_ => random.Next()).Take(random.Next(6)).Select(Same).ToArray();
            Sync(Rows(from), to);
        }
    }

    [Fact]
    public void Everything_at_once_still_ends_up_as_asked()
    {
        Sync(Rows("a", "b", "c", "d"), Same("d"), new Row("x", "x"), new Row("b", "fixed"), Same("a"));
    }

    [Fact]
    public void An_empty_target_empties_the_list()
    {
        Assert.Empty(Sync(Rows("a", "b")).Ids);
    }
}
