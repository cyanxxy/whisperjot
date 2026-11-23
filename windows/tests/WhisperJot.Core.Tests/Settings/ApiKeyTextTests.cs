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

using WhisperJot.Core.Secrets;

namespace WhisperJot.Core.Tests.Settings;

public sealed class ApiKeyTextTests
{
    [Theory]
    [InlineData("sk-or-v1-abc", "sk-or-v1-abc")]
    [InlineData("  sk-or-v1-abc\r\n", "sk-or-v1-abc")]
    [InlineData("sk-or-\nv1-abc", "sk-or-v1-abc")]
    [InlineData("\"sk-or-v1-abc\"", "sk-or-v1-abc")]
    [InlineData("Bearer sk-or-v1-abc", "sk-or-v1-abc")]
    [InlineData("\u200Bsk-or-v1\u00A0-abc\uFEFF", "sk-or-v1-abc")]
    public void A_key_is_freed_of_what_the_copy_brought_along(string pasted, string key)
    {
        Assert.Equal(key, ApiKeyText.Clean(pasted));
        Assert.Null(ApiKeyText.Problem(key));
    }

    [Theory]
    [InlineData("   ")]
    [InlineData("sk–or–v1")] // dashes a word processor changed
    public void What_cannot_be_a_key_is_caught_before_it_is_sent(string pasted)
    {
        Assert.NotNull(ApiKeyText.Problem(ApiKeyText.Clean(pasted)));
    }
}
