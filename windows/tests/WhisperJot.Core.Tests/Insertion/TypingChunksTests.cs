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

using WhisperJot.Core.Insertion;

namespace WhisperJot.Core.Tests.Insertion;

public sealed class TypingChunksTests
{
    [Fact]
    public void A_crlf_on_a_batch_boundary_stays_in_one_batch()
    {
        var text = new string('a', 31) + "\r\nnext line";

        var chunks = TypingChunks.Split(text, 32).Select(r => text[r]).ToList();

        Assert.Equal(new string('a', 31) + "\r\n", chunks[0]);
        Assert.Equal("next line", chunks[1]);
    }

    [Fact]
    public void A_surrogate_pair_on_a_batch_boundary_stays_in_one_batch()
    {
        var text = new string('a', 31) + "😀b";

        var chunks = TypingChunks.Split(text, 32).Select(r => text[r]).ToList();

        Assert.Equal(new string('a', 31) + "😀", chunks[0]);
        Assert.Equal("b", chunks[1]);
    }

    [Fact]
    public void The_batches_cover_the_text_exactly_once()
    {
        var text = string.Concat(Enumerable.Repeat("word \r\n😀 ", 40));

        Assert.Equal(text, string.Concat(TypingChunks.Split(text, 32).Select(r => text[r])));
    }
}
