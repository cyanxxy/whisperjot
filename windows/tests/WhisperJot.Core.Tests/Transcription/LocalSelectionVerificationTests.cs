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

using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription.Gguf;

namespace WhisperJot.Core.Tests.Transcription;

public sealed class LocalSelectionVerificationTests
{
    [Fact]
    public void Every_picker_transition_keeps_the_other_model_and_resolves_the_selected_one()
    {
        var imported = LocalModels.BuiltIn[^1] with { Id = "import-fixture", Repository = "", DisplayName = "Fixture" };
        var catalog = LocalModels.BuiltIn.Append(imported).ToArray();
        Assert.Equal(catalog.Length, catalog.DistinctBy(m => m.Id).Count());
        foreach (var language in DictationLanguages.All)
        {
            var initial = new SettingsSnapshot { DictationLanguage = language.Code };
            var picker = LocalModelAdvice.Picker(language.Code, [imported]);
            Assert.Equal(catalog.Select(m => m.Id).Order(), picker.Select(row => row.Model.Id).Order());
            Assert.Equal(ModelBadge.Recommended, picker[0].Badge);
            Assert.Single(picker, row => row.Badge == ModelBadge.Recommended);
            Assert.Equal(imported, picker[^1].Model);
            foreach (var first in catalog)
            {
                var before = LocalModels.Choose(initial, first);
                foreach (var second in catalog)
                {
                    bool parakeet = ParakeetModel.All.Contains(second);
                    var service = parakeet ? TranscriptionProvider.Parakeet : TranscriptionProvider.Gguf;
                    var after = LocalModels.Choose(before, second);
                    var expected = before with
                    {
                        TranscriptionProvider = service,
                        ParakeetVariant = parakeet ? second.Id : before.ParakeetVariant,
                        GgufModelId = parakeet ? before.GgufModelId : second.Id,
                    };
                    Assert.Equal(expected, after);
                    Assert.Equal(first != second, LocalModels.LoadsDifferently(before, after));
                    Assert.Equal(second, LocalModels.Chosen(service, after, [imported], "en"));
                    Assert.Equal(second.IsImported ? null : second, LocalModels.Chosen(service, after, [], "en"));
                }
            }
        }
    }
}
