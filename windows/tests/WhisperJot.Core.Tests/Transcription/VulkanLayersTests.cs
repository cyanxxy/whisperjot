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

using WhisperJot.Core.Transcription.Gguf;

namespace WhisperJot.Core.Tests.Transcription;

/// <summary>
/// Which Vulkan layers the GGUF runtime starts with. The crash this prevents
/// cannot be simulated, so what is tested is the one decision: leave other
/// programs' layers out unless the user has said otherwise.
/// </summary>
public sealed class VulkanLayersTests
{
    [Theory]
    [InlineData(null)]
    [InlineData("")]
    public void ImplicitLayersAreLeftOutByDefault(string? current) =>
        Assert.Equal("~implicit~", VulkanLayers.Default(current));

    [Theory]
    [InlineData("~all~")]
    [InlineData("VK_LAYER_none")]
    [InlineData("~implicit~")]
    public void AValueTheUserSetIsLeftAlone(string current) =>
        Assert.Null(VulkanLayers.Default(current));

    /// <summary>The loader's documented name, which a typo would silently disarm.</summary>
    [Fact]
    public void TheVariableIsTheLoadersLayerDisableFilter() =>
        Assert.Equal("VK_LOADER_LAYERS_DISABLE", VulkanLayers.Variable);
}
