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

using System.Text.Json;

namespace WhisperJot.Core.Tests;

/// <summary>
/// The language-neutral fixtures in shared/vectors. The macOS suite generates
/// and checks them against the Swift implementation; this suite replays them
/// against the C# port, so a behaviour change on either side fails CI.
/// </summary>
internal static class SharedVectors
{
    private static readonly JsonSerializerOptions Options = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        PropertyNameCaseInsensitive = true,
    };

    /// <summary>Deserializes the vector <paramref name="name"/> (copied next to the test binary).</summary>
    public static T Load<T>(string name)
    {
        var path = Path.Combine(AppContext.BaseDirectory, "vectors", name);
        using var stream = File.OpenRead(path);
        return JsonSerializer.Deserialize<T>(stream, Options)
            ?? throw new InvalidDataException($"Vector {name} is empty.");
    }
}
