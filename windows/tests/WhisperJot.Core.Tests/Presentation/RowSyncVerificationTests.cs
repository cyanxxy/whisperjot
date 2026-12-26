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
using System.Collections.Specialized;
using WhisperJot.Core.Presentation;

namespace WhisperJot.Core.Tests.Presentation;

public sealed class RowSyncVerificationTests
{
    private sealed record Row(int Index, string Id, bool Changed);

    // Every ordered subset of five distinct ids, including empty. The
    // case-sensitive pair is deliberate. Neither row may stand for the other.
    private static IEnumerable<int[]> Orders(int[] prefix, int unused)
    {
        yield return prefix;
        for (int id = 0; id < 5; id++)
        {
            if ((unused & (1 << id)) != 0)
            {
                foreach (var tail in Orders([.. prefix, id], unused ^ (1 << id)))
                {
                    yield return tail;
                }
            }
        }
    }

    private static int Members(IEnumerable<int> order) => order.Aggregate(0, (bits, i) => bits | (1 << i));

    [Fact(Explicit = true)]
    public void Every_ordered_subset_and_content_change_retains_the_right_objects()
    {
        var token = TestContext.Current.CancellationToken;
        string[] ids = ["a", "A", "two", "three", "four"];
        var original = ids.Select((id, i) => new Row(i, id, false)).ToArray();
        var fresh = original.Select(row => row with { }).ToArray();
        var edited = original.Select(row => row with { Changed = true }).ToArray();
        var orders = Orders([], 31).Select(order => (Order: order, Mask: Members(order))).ToArray();
        Assert.Equal(326, orders.Length);
        int checkedCases = 0;
        foreach (var from in orders)
        {
            token.ThrowIfCancellationRequested();
            var initial = from.Order.Select(i => original[i]).ToArray();
            foreach (var to in orders)
            {
                var wanted = new Row[to.Order.Length];
                int common = from.Mask & to.Mask;
                for (int changed = common; ; changed = (changed - 1) & common)
                {
                    for (int j = 0; j < wanted.Length; j++)
                    {
                        int id = to.Order[j];
                        wanted[j] = (changed & (1 << id)) == 0 ? fresh[id] : edited[id];
                    }
                    var rows = new ObservableCollection<Row>(initial);
                    rows.CollectionChanged += CheckNotification;
                    RowSync.Apply(rows, wanted, row => row.Id, (old, next) => old == next);
                    if (rows.Count != wanted.Length)
                    {
                        Assert.Fail("Lost or duplicated a row");
                    }
                    for (int j = 0; j < wanted.Length; j++)
                    {
                        int id = to.Order[j];
                        var expected = ((common & ~changed) & (1 << id)) != 0 ? original[id] : wanted[j];
                        if (!ReferenceEquals(rows[j], expected))
                        {
                            Assert.Fail($"From {string.Join(',', from.Order)} to {string.Join(',', to.Order)}, edits={changed}, index={j}");
                        }
                    }
                    checkedCases++;
                    if (changed == 0)
                    {
                        break;
                    }
                }
            }
        }
        Assert.Equal(1_317_161, checkedCases);
    }

    // ObservableCollection.Move and CollectionChanged, .NET 10 reference,
    // checked 2026-12-26. Every intermediate list can reach a UI observer.
    private static void CheckNotification(object? sender, NotifyCollectionChangedEventArgs args)
    {
        var rows = (ObservableCollection<Row>)sender!;
        if (args.Action == NotifyCollectionChangedAction.Reset)
        {
            Assert.Fail("The list was reset");
        }
        int seen = 0;
        for (int i = 0; i < rows.Count; i++)
        {
            int bit = 1 << rows[i].Index;
            if ((seen & bit) != 0)
            {
                Assert.Fail("A row id appeared twice during refresh");
            }
            seen |= bit;
        }
    }
}
