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

using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Transcription;

public sealed class GeminiConfigTests
{
    [Theory]
    [InlineData("", true)]
    [InlineData("https://generativelanguage.googleapis.com", true)]
    [InlineData("  https://proxy.example.com/gemini  ", true)]
    [InlineData("https://localhost", true)]
    [InlineData("https://", false)]
    [InlineData("https://g", false)]
    [InlineData("http://generativelanguage.googleapis.com", false)]
    [InlineData("generativelanguage.googleapis.com", false)]
    public void Endpoint_override_must_be_https_with_a_real_host(string raw, bool usable)
    {
        Assert.Equal(usable, GeminiConfig.EndpointOverrideProblem(raw) is null);
    }

    [Theory]
    [InlineData("", true)]
    [InlineData("gemini-3.5-transcribe", true)]
    [InlineData("my_model.v2", true)]
    [InlineData("gemini 3.5", false)]
    [InlineData("models/gemini-3.5", false)]
    [InlineData("gemini?x=1", false)]
    public void Model_override_is_letters_digits_dots_and_dashes(string raw, bool usable)
    {
        Assert.Equal(usable, GeminiConfig.ModelOverrideProblem(raw) is null);
    }

    [Fact]
    public void The_shipping_model_is_a_product_decision()
    {
        Assert.Equal("gemini-3.5-transcribe", GeminiConfig.Default.TranscribeModel);
        Assert.Equal("gemini-3.5-flash-lite", GeminiConfig.Default.CleanupModel);
        Assert.Equal(new Uri("https://generativelanguage.googleapis.com"), GeminiConfig.Default.Endpoint);
    }
}
