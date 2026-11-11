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

using WhisperJot.Core.Storage;
using WhisperJot.Core.Tests.History;

namespace WhisperJot.Core.Tests.Storage;

public sealed class DataFolderLockTests
{
    [Fact]
    public void A_second_owner_is_refused_until_the_first_lets_go()
    {
        using var temp = new TempLayout();

        using (var first = DataFolderLock.TryAcquire(temp.Layout))
        {
            Assert.NotNull(first);
            Assert.Null(DataFolderLock.TryAcquire(temp.Layout));
        }

        using var next = DataFolderLock.TryAcquire(temp.Layout);
        Assert.NotNull(next);
    }
}
