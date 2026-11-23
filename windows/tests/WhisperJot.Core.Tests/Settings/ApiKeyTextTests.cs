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
    private sealed record Case(string Pasted, string Key, string? Problem);

    private sealed record Vector(IReadOnlyList<Case> Cases);

    [Fact]
    public void A_pasted_key_becomes_what_it_does_on_macOS()
    {
        Assert.All(SharedVectors.Load<Vector>("api-key-text.json").Cases, c =>
        {
            var key = ApiKeyText.Clean(c.Pasted);
            Assert.Equal((c.Key, c.Problem), (key, ApiKeyText.Problem(key)));
        });
    }
}
