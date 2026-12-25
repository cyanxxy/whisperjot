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

using Microsoft.UI.Xaml.Controls;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription;
using WhisperJot.Core.Transcription.Gguf;

namespace WhisperJot.App.Pages;

/// <summary>The languages the user speaks.</summary>
public sealed partial class TranscriptionPage
{
    /// <summary>By name, for someone looking for theirs.</summary>
    private readonly List<SpokenLanguage> _languages =
        SpokenLanguages.Catalog.OrderBy(language => language.Name, StringComparer.CurrentCulture).ToList();

    private void ShowLanguages()
    {
        var codes = _services.Settings.Current.SpokenLanguageCodes;
        var spoken = _languages.Where(language => codes.Contains(language.Code, StringComparer.Ordinal)).ToList();
        SpokenButton.Content = spoken.Count switch
        {
            0 => "Any language",
            <= 3 => string.Join(", ", spoken.Select(language => language.Name)),
            _ => $"{spoken.Count} languages",
        };
        if (!SelectedCodes().SequenceEqual(codes, StringComparer.Ordinal))
        {
            _loading = true;
            SpokenList.SelectedItems.Clear();
            foreach (var language in spoken)
            {
                SpokenList.SelectedItems.Add(language);
            }
            _loading = false;
        }
        var model = Service.RunsOnThisPc() ? _services.ChosenLocalModel(Service) : null;
        var unheard = model is null ? [] : LocalModels.Unheard(model, new SpokenLanguages(codes));
        UnheardBar.IsOpen = unheard.Count > 0;
        UnheardBar.Message = model is null || unheard.Count == 0
            ? ""
            : $"{model.DisplayName} does not know {string.Join(", ", unheard.Select(language => language.Name))}. It writes something else instead: choose another model or a cloud service for that.";
    }

    private List<string> SelectedCodes() =>
        SpokenList.SelectedItems.OfType<SpokenLanguage>().Select(language => language.Code).Order(StringComparer.Ordinal).ToList();

    private void OnSpokenChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_loading)
        {
            var codes = SelectedCodes();
            _services.Settings.Update(s => s with { SpokenLanguageCodes = codes });
        }
    }
}
