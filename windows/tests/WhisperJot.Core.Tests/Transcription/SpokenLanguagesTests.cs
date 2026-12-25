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
using WhisperJot.Core.Transcription;
using WhisperJot.Core.Transcription.Gguf;

namespace WhisperJot.Core.Tests.Transcription;

/// <summary>What each service is told about the languages, and which answers are refused, replayed from the macOS-generated vector.</summary>
public sealed class SpokenLanguagesTests
{
    private sealed record Vector(
        IReadOnlyList<LanguageCase> Catalog, IReadOnlyList<HintCase> Hints, IReadOnlyList<AnswerCase> Answers, IReadOnlyList<UnheardCase> Unheard);

    private sealed record LanguageCase(string Code, string Script);

    private sealed record HintCase(string Provider, IReadOnlyList<string> Languages, IReadOnlyList<HintField> Fields);

    private sealed record HintField(string Name, string Value);

    private sealed record AnswerCase(IReadOnlyList<string> Languages, string Text, bool Plausible);

    private sealed record UnheardCase(string Provider, IReadOnlyList<string> Languages, IReadOnlyList<string> Unheard);

    private static Vector Load() => SharedVectors.Load<Vector>("spoken-languages.json");

    [Fact]
    public void The_languages_and_their_alphabets_match_macOS() => Assert.Equal(
        Load().Catalog.Select(language => (language.Code, Enum.Parse<LanguageScript>(language.Script, ignoreCase: true))),
        SpokenLanguages.Catalog.Select(language => (language.Code, language.Script)));

    [Fact]
    public void Every_service_is_told_what_macOS_tells_it()
    {
        var replayed = new HashSet<TranscriptionProvider>();
        foreach (var hint in Load().Hints)
        {
            // Apple Speech is a macOS service.
            if (TranscriptionProviderInfo.TryParse(hint.Provider, out var provider))
            {
                replayed.Add(provider);
                Assert.Equal(hint.Fields.Select(field => (field.Name, field.Value)), new SpokenLanguages(hint.Languages).HintFields(provider));
            }
        }
        Assert.Equal(Enum.GetValues<TranscriptionProvider>().Order(), replayed.Order());
    }

    [Fact]
    public void The_same_answers_are_refused_as_on_macOS() => Assert.All(
        Load().Answers,
        answer => Assert.Equal(answer.Plausible, new SpokenLanguages(answer.Languages).CouldHaveWritten(answer.Text)));

    [Fact]
    public void Parakeet_warns_about_the_same_languages_as_on_macOS() => Assert.All(
        Load().Unheard.Where(unheard => unheard.Provider == TranscriptionProvider.Parakeet.StableId()),
        unheard => Assert.Equal(
            unheard.Unheard, LocalModels.Unheard(ParakeetModel.V3, new SpokenLanguages(unheard.Languages)).Select(language => language.Code)));

    [Fact]
    public void A_language_written_another_way_on_this_pc_is_not_called_unheard()
    {
        // Filipino: "tl" in the shared list, "fil" in the models'.
        var whisper = LocalModels.BuiltIn.First(model => model.Id == "whisper_large_v3_turbo");
        Assert.Empty(LocalModels.Unheard(whisper, new SpokenLanguages(["tl", "fa", "no"])));
    }
}
