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

using System.Buffers.Binary;
using System.Text;
using WhisperJot.Core.History;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription;
using WhisperJot.Core.Transcription.Gguf;

namespace WhisperJot.Core.Tests.Transcription;

public sealed class LocalModelChoiceTests
{
    [Fact]
    public void Every_model_has_its_own_id_and_its_own_file_on_this_pc()
    {
        // Two files of one name would each read as the other installed: KB-Whisper's
        // and NB-Whisper's are called the same and are the same size.
        Assert.Equal(LocalModels.BuiltIn.Count, LocalModels.BuiltIn.Select(m => m.Id).Distinct().Count());
        Assert.Equal(LocalModels.BuiltIn.Count, LocalModels.BuiltIn.Select(m => m.LocalName).Distinct(StringComparer.OrdinalIgnoreCase).Count());
    }

    public static TheoryData<string> Languages => [.. DictationLanguages.All.Select(language => language.Code)];

    [Theory]
    [MemberData(nameof(Languages))]
    public void Every_language_has_one_recommended_model_and_it_knows_the_language(string language)
    {
        var advice = LocalModelAdvice.For(language);

        Assert.Equal(ModelBadge.Recommended, advice[0].Badge);
        Assert.Single(advice, a => a.Badge == ModelBadge.Recommended);
        Assert.All(advice, a => Assert.True(LocalModels.Supports(a.Model, language), $"{a.Model.Id} does not know {language}"));
        Assert.Equal(advice.Count, advice.Select(a => a.Model.Id).Distinct().Count());
    }

    [Theory]
    [MemberData(nameof(Languages))]
    public void The_picker_lists_every_model_once(string language)
    {
        var picker = LocalModelAdvice.Picker(language, []);

        Assert.Equal(LocalModels.BuiltIn.Select(m => m.Id).Order(), picker.Select(p => p.Model.Id).Order());
    }

    [Theory]
    [InlineData("", "nl", "nl")]
    [InlineData("", "nb", "no")]
    [InlineData("", "xx", "en")]
    [InlineData("auto", "nl", "auto")]
    [InlineData("fr", "nl", "fr")]
    public void The_language_is_the_chosen_one_else_windows_own(string chosen, string system, string language)
    {
        Assert.Equal(language, DictationLanguages.Resolve(chosen, system));
    }

    [Theory]
    [InlineData("fr", "en", "fr")] // picked for these models
    [InlineData("", "fa", "fa")]
    [InlineData("", "en fa", "auto")] // naming one would bend the other
    [InlineData("", "", "nl")]
    public void The_language_in_use_follows_the_ones_the_user_speaks(string picked, string spoken, string language)
    {
        var settings = new SettingsSnapshot
        {
            DictationLanguage = picked,
            SpokenLanguageCodes = spoken.Split(' ', StringSplitOptions.RemoveEmptyEntries),
        };
        Assert.Equal(language, DictationLanguages.InUse(settings, "nl"));
    }

    [Theory]
    [InlineData("whisper_large_v3_turbo", "nl", "nl")]
    [InlineData("whisper_large_v3_turbo", "fil", "tl")]
    [InlineData("whisper_large_v3_turbo", "auto", null)]
    [InlineData("parakeet-tdt-0.6b-v3", "nl", null)]
    // Cohere cannot tell languages apart: told Windows' own rather than nothing.
    [InlineData("cohere_transcribe", "auto", "nl")]
    // A fine-tune for one language is told that one, whatever is chosen.
    [InlineData("nb_whisper_medium", "nl", "no")]
    [InlineData("kb_whisper_medium", "auto", "sv")]
    public void A_model_is_told_the_language_it_can_use(string id, string language, string? hint)
    {
        var model = LocalModels.BuiltIn.First(m => m.Id == id);
        Assert.Equal(hint, LocalModels.LanguageHint(model, language, "nl"));
    }

    [Fact]
    public void Choosing_a_model_chooses_its_service_and_keeps_the_other_services_choice()
    {
        var settings = LocalModels.Choose(new SettingsSnapshot(), ParakeetModel.Ultra);
        Assert.Equal(TranscriptionProvider.Parakeet, settings.TranscriptionProvider);

        settings = LocalModels.Choose(settings, LocalModels.CohereTranscribe);

        Assert.Equal(TranscriptionProvider.Gguf, settings.TranscriptionProvider);
        Assert.Equal(LocalModels.CohereTranscribe, LocalModels.Chosen(TranscriptionProvider.Gguf, settings, [], "en"));
        Assert.Equal(ParakeetModel.Ultra, LocalModels.Chosen(TranscriptionProvider.Parakeet, settings, [], "en"));
    }

    [Fact]
    public void A_removed_import_is_not_replaced_by_a_model_nobody_chose()
    {
        var settings = new SettingsSnapshot { TranscriptionProvider = TranscriptionProvider.Gguf, GgufModelId = "custom-0123456789abcdef" };
        Assert.Null(LocalModels.Chosen(TranscriptionProvider.Gguf, settings, [], "en"));
    }

    [Fact]
    public void Choosing_another_local_model_re_sends_what_waited_for_the_first()
    {
        var before = LocalModels.Choose(new SettingsSnapshot(), ParakeetModel.V3);
        Assert.Equal(DrainTrigger.TranscriptionConfigChanged,
            DrainTriggerRules.ForConfigChange(before, LocalModels.Choose(before, ParakeetModel.Ultra)));
    }
}

public sealed class ImportedModelsTests : IDisposable
{
    private readonly ModelSandbox _box = new();
    private readonly string _source = Path.Combine(Path.GetTempPath(), $"import-{Guid.NewGuid():N}.gguf");

    public void Dispose()
    {
        File.Delete(_source);
        _box.Dispose();
    }

    private ImportedModels Imports => new(_box.Root);

    /// <summary>A GGUF header with these text entries, then some weights.</summary>
    private static byte[] Gguf(params (string Key, string Value)[] entries)
    {
        using var stream = new MemoryStream();
        using var writer = new BinaryWriter(stream);
        void Text(string value)
        {
            var bytes = Encoding.UTF8.GetBytes(value);
            writer.Write((ulong)bytes.Length);
            writer.Write(bytes);
        }

        writer.Write("GGUF"u8);
        writer.Write(3u);
        writer.Write(0ul);
        writer.Write((ulong)entries.Length + 2);
        // A vocabulary with an empty token and an array of numbers: both are stepped over.
        Text("tokenizer.tokens");
        writer.Write(9u);
        writer.Write(8u);
        writer.Write(2ul);
        Text("");
        Text("a");
        Text("numbers");
        writer.Write(9u);
        writer.Write(4u);
        writer.Write(3ul);
        writer.Write(new byte[12]);
        foreach (var (key, value) in entries)
        {
            Text(key);
            writer.Write(8u);
            Text(value);
        }
        writer.Write(new byte[64]);
        return stream.ToArray();
    }

    private async Task<GgufModel> Import(byte[] file)
    {
        await File.WriteAllBytesAsync(_source, file, TestContext.Current.CancellationToken);
        return await Imports.ImportAsync(_source, progress: null, TestContext.Current.CancellationToken);
    }

    [Fact]
    public async Task An_imported_model_is_offered_and_found_again()
    {
        var model = await Import(Gguf(("general.architecture", "whisper"), ("general.name", "My Whisper")));

        var listed = Assert.Single(Imports.List());
        Assert.Equal(("My Whisper", "whisper", model.Id), (listed.DisplayName, listed.Architecture, listed.Id));
        Assert.True(GgufCatalog.IsInstalled(_box.Root, listed));
        Assert.True(listed.IsImported);
        Assert.True(File.Exists(_source));
    }

    [Fact]
    public async Task The_same_file_twice_is_one_model()
    {
        var file = Gguf(("general.architecture", "whisper"));
        await Import(file);
        await Import(file);
        Assert.Single(Imports.List());
    }

    [Theory]
    [InlineData("llama", "a llama model")]
    [InlineData("silero_vad", "a silero_vad model")]
    public async Task A_model_that_does_not_transcribe_is_refused_by_name(string architecture, string says)
    {
        var error = await Assert.ThrowsAsync<GgufInstallException>(() => Import(Gguf(("general.architecture", architecture))));
        Assert.Contains(says, error.Message, StringComparison.Ordinal);
        Assert.Empty(Imports.List());
    }

    [Fact]
    public async Task A_file_that_is_no_model_is_refused_and_nothing_is_left_behind()
    {
        await Assert.ThrowsAsync<GgufInstallException>(() => Import("not a model at all"u8.ToArray()));
        Assert.False(Directory.Exists(GgufCatalog.Directory(_box.Root)) && Directory.EnumerateFileSystemEntries(GgufCatalog.Directory(_box.Root)).Any());
    }

    [Fact]
    public async Task A_removed_import_is_gone()
    {
        var model = await Import(Gguf(("general.architecture", "gigaam")));
        Imports.Remove(model);
        Assert.Empty(Imports.List());
        Assert.False(GgufCatalog.IsInstalled(_box.Root, model));
    }

    [Fact]
    public async Task A_torn_copy_is_not_offered()
    {
        var model = await Import(Gguf(("general.architecture", "whisper")));
        await File.WriteAllBytesAsync(GgufCatalog.FilePath(_box.Root, model), [1, 2, 3], TestContext.Current.CancellationToken);
        Assert.Empty(Imports.List());
    }

    [Fact]
    public void A_header_that_claims_the_moon_is_refused_before_anything_is_reserved()
    {
        var file = Gguf(("general.architecture", "whisper"));
        BinaryPrimitives.WriteUInt64LittleEndian(file.AsSpan(16), ulong.MaxValue);
        Assert.Throws<InvalidDataException>(() => GgufHeader.Read(new MemoryStream(file)));
    }

    [Fact]
    public void Every_cut_short_header_is_refused_rather_than_read_past()
    {
        var file = Gguf(("general.architecture", "whisper"));
        for (var length = 0; length < file.Length - 64; length++)
        {
            Assert.Throws<InvalidDataException>(() => GgufHeader.Read(new MemoryStream(file[..length])));
        }
    }
}

public sealed class GpuHealthTests : IDisposable
{
    private readonly ModelSandbox _box = new();

    public void Dispose() => _box.Dispose();

    private GpuHealth Health(string version = "1.0") => new(_box.Root, version);

    [Fact]
    public void A_gpu_that_failed_is_left_alone_by_every_model_until_the_app_updates()
    {
        Health().RememberFailure("Iris Xe", "device lost");

        Assert.NotNull(Health().Failure("Iris Xe", "whisper"));
        Assert.Null(Health().Failure("RTX 4070", "whisper"));
        Assert.Null(Health("1.1").Failure("Iris Xe", "whisper"));
    }

    [Fact]
    public void A_gpu_slow_with_one_model_is_still_used_for_the_others()
    {
        Health().RememberSlow("Iris Xe", "whisper", "900 ms against 800 ms");

        Assert.True(Health().Failure("Iris Xe", "whisper")?.Slow);
        Assert.Null(Health().Failure("Iris Xe", "parakeet"));
    }

    [Fact]
    public void Asking_for_the_gpu_again_forgets()
    {
        Health().RememberSlow("Iris Xe", "whisper", "slow");
        Health().Clear();
        Assert.Null(Health().Failure("Iris Xe", "whisper"));
    }

    [Fact]
    public void A_broken_record_does_not_stop_the_model()
    {
        Directory.CreateDirectory(_box.Root.Root);
        File.WriteAllText(Path.Combine(_box.Root.Root, "gpu-failures.json"), "{ not json");
        Assert.Null(Health().Failure("Iris Xe", "whisper"));
        Health().RememberFailure("Iris Xe", "device lost");
        Assert.NotNull(Health().Failure("Iris Xe", "whisper"));
    }
}

public sealed class SpeechGateTests : IDisposable
{
    private readonly string _pcm = Path.Combine(Path.GetTempPath(), $"gate-{Guid.NewGuid():N}.pcm");
    private readonly Service _service = new();
    private bool? _verdict = false;
    private bool _enabled = true;

    public SpeechGateTests() => File.WriteAllBytes(_pcm, new byte[3200]);

    public void Dispose() => File.Delete(_pcm);

    private sealed class Service : ITranscriptionService
    {
        public int Asked { get; private set; }

        public Task<TranscriptionResult> TranscribeAsync(
            string pcmPath, TimeSpan duration, DictationContext context, CancellationToken cancellationToken)
        {
            Asked++;
            return Task.FromResult(new TranscriptionResult("words", "words", "model"));
        }
    }

    private sealed class Detector(SpeechGateTests test) : ISpeechDetector
    {
        public Task<bool?> ContainsSpeechAsync(float[] samples, CancellationToken cancellationToken) => Task.FromResult(test._verdict);
    }

    private Task<TranscriptionResult> Transcribe(string? path = null) =>
        new SpeechGatedTranscriptionService(_service, new Detector(this), () => _enabled)
            .TranscribeAsync(path ?? _pcm, TimeSpan.FromSeconds(1), DictationContext.Empty, CancellationToken.None);

    [Fact]
    public async Task Nobody_speaking_never_reaches_a_service()
    {
        var error = await Assert.ThrowsAsync<TranscriptionException>(() => Transcribe());
        Assert.Equal(TranscriptionErrorKind.NoSpeech, error.Kind);
        Assert.Equal(0, _service.Asked);
    }

    [Fact]
    public async Task A_detector_that_cannot_say_costs_nobody_their_words()
    {
        _verdict = null;
        await Transcribe();
        Assert.Equal(1, _service.Asked);
    }

    [Fact]
    public async Task Switched_off_the_detector_is_not_asked()
    {
        _enabled = false;
        await Transcribe();
        Assert.Equal(1, _service.Asked);
    }

    [Fact]
    public async Task A_recording_that_cannot_be_read_here_is_the_services_to_report()
    {
        await Transcribe(_pcm + ".missing");
        Assert.Equal(1, _service.Asked);
    }
}
