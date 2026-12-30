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
using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription.Gguf;

namespace WhisperJot.Core.Tests.Transcription;

public sealed class ModelFileVerificationTests
{
    private static string Source(string name) =>
        Path.Combine(Environment.GetEnvironmentVariable("JOT_MODEL_CASES")
            ?? throw new InvalidOperationException("Run scripts/verify.sh for synthetic model files"), name);

    private sealed class Progress(Action<double> report) : IProgress<double>
    {
        public void Report(double value) => report(value);
    }

    // ggml/include/gguf.h in transcribe.cpp af4ea6d, reviewed 2026-12-26.
    // These are synthetic data files. No native model is loaded.
    [Fact(Explicit = true)]
    public async Task Each_supported_family_round_trips_and_selection_survives_reload()
    {
        var token = TestContext.Current.CancellationToken;
        using var box = new ModelSandbox();
        var imports = new ImportedModels(box.Root);
        using var data = JsonDocument.Parse(await File.ReadAllBytesAsync(Source("rows.json"), token));
        Assert.Equal(42, data.RootElement.GetArrayLength());
        var ids = new HashSet<string>(StringComparer.Ordinal);
        foreach (var item in data.RootElement.EnumerateArray())
        {
            string source = Source(item.GetProperty("file").GetString()!);
            var expected = await File.ReadAllBytesAsync(source, token);
            using var stream = new MemoryStream(expected);
            var header = GgufHeader.Read(stream);
            Assert.Equal(item.GetProperty("family").GetString(), header.Architecture);
            Assert.Equal(item.GetProperty("name").GetString(), header.Name);
            Assert.Equal("fixture", header.License);
            Assert.Equal(item.GetProperty("languages").EnumerateArray().Select(e => e.GetString()), header.Languages);
            if (!item.GetProperty("importing").GetBoolean())
            {
                await Assert.ThrowsAsync<GgufInstallException>(() => imports.ImportAsync(source, null, token));
                Assert.Equal(ids.Count, imports.List().Count);
                continue;
            }
            var model = await imports.ImportAsync(source, null, token);
            Assert.True(ids.Add(model.Id));
            Assert.Equal(item.GetProperty("display").GetString(), model.DisplayName);
            Assert.Equal(header.Languages, model.Languages);
            Assert.Equal(header.License, model.Licence);
            Assert.True(model.IsImported);
            Assert.Equal(model.Id, (await imports.ImportAsync(source, null, token)).Id);
            var installed = GgufCatalog.FilePath(box.Root, model);
            Assert.Equal(expected, await File.ReadAllBytesAsync(installed, token));
            var choices = new ImportedModels(box.Root).List();
            Assert.Equal(ids.Count, choices.Count);
            var saved = LocalModels.Choose(new SettingsSnapshot(), model);
            var selected = LocalModels.Chosen(saved.TranscriptionProvider, saved, choices, "en");
            Assert.NotNull(selected);
            Assert.Equal(model.Id, selected.Id);
            Assert.Equal(model.DisplayName, selected.DisplayName);
            Assert.Single(LocalModelAdvice.Picker("en", choices), row => row.Model.Id == selected.Id);
        }
        Assert.Equal(36, ids.Count);
        foreach (var item in imports.List())
        {
            var saved = LocalModels.Choose(new SettingsSnapshot(), item);
            await imports.RemoveAsync(item, token);
            Assert.Null(LocalModels.Chosen(saved.TranscriptionProvider, saved, imports.List(), "en"));
            Assert.False(GgufCatalog.IsInstalled(box.Root, item));
        }
        Assert.Empty(Directory.GetFiles(GgufCatalog.Directory(box.Root)));
    }

    [Fact(Explicit = true)]
    public async Task Interrupted_tensor_descriptors_are_not_published()
    {
        var token = TestContext.Current.CancellationToken;
        using var box = new ModelSandbox();
        var imports = new ImportedModels(box.Root);
        Directory.CreateDirectory(box.Root.Root);
        string source = Path.Combine(box.Root.Root, "cut.gguf");
        using var data = JsonDocument.Parse(await File.ReadAllBytesAsync(Source("rows.json"), token));
        int cuts = 0, accepted = 0;
        foreach (var item in data.RootElement.EnumerateArray())
        {
            if (item.GetProperty("family").GetString() != "whisper" || item.GetProperty("name").GetString() is not null)
            {
                continue;
            }
            var input = await File.ReadAllBytesAsync(Source(item.GetProperty("file").GetString()!), token);
            int start = item.GetProperty("metadata").GetInt32();
            int end = item.GetProperty("descriptor").GetInt32();
            for (int length = start; length < end; length++)
            {
                cuts++;
                await File.WriteAllBytesAsync(source, input.AsMemory(0, length), token);
                try
                {
                    var model = await imports.ImportAsync(source, null, token);
                    Assert.True(GgufCatalog.IsInstalled(box.Root, Assert.Single(imports.List())));
                    await imports.RemoveAsync(model, token);
                    accepted++;
                }
                catch (GgufInstallException)
                {
                    Assert.Empty(imports.List());
                }
            }
        }
        Assert.Equal(92, cuts);
        Assert.True(accepted == 0, $"offered {accepted} of {cuts} files missing a declared tensor descriptor");
    }

    [Fact(Explicit = true)]
    public async Task Cancellation_before_and_at_each_copy_boundary_keeps_the_original()
    {
        var token = TestContext.Current.CancellationToken;
        var source = Source("large.gguf");
        var data = await File.ReadAllBytesAsync(source, token);
        foreach (int stop in new[] { 0, 1, 2, 3, 4 })
        {
            using var box = new ModelSandbox();
            var imports = new ImportedModels(box.Root);
            using var cancel = CancellationTokenSource.CreateLinkedTokenSource(token);
            int calls = 0;
            var progress = new Progress(fraction =>
            {
                calls++;
                Assert.Equal(Math.Min((long)calls << 20, data.Length) / (double)data.Length, fraction);
                Assert.Empty(imports.List());
                if (stop == calls) { cancel.Cancel(); }
            });
            if (stop == 0) { await cancel.CancelAsync(); }
            if (stop < 4)
            {
                await Assert.ThrowsAnyAsync<OperationCanceledException>(() => imports.ImportAsync(source, progress, cancel.Token));
                Assert.Equal(stop, calls);
                Assert.Empty(imports.List());
            }
            else
            {
                var copy = await imports.ImportAsync(source, progress, cancel.Token);
                Assert.Equal(3, calls);
                Assert.Single(imports.List());
                await imports.RemoveAsync(copy, token);
            }
            Assert.Empty(Directory.GetFiles(GgufCatalog.Directory(box.Root)));
            Assert.Equal(data, await File.ReadAllBytesAsync(source, token));
        }
    }

    [Fact(Explicit = true)]
    public async Task A_refused_manifest_leaves_no_unlisted_model()
    {
        var token = TestContext.Current.CancellationToken;
        using var box = new ModelSandbox();
        var imports = new ImportedModels(box.Root);
        string source = Source("large.gguf");
        var original = await File.ReadAllBytesAsync(source, token);
        var model = await imports.ImportAsync(source, null, token);
        await imports.RemoveAsync(model, token);
        string installed = GgufCatalog.FilePath(box.Root, model);
        string manifest = Path.ChangeExtension(installed, ".json");
        Directory.CreateDirectory(manifest);
        await Assert.ThrowsAsync<GgufInstallException>(() => imports.ImportAsync(source, null, token));
        Assert.Empty(new ImportedModels(box.Root).List());
        Assert.Empty(Directory.GetFiles(GgufCatalog.Directory(box.Root), "*.partial"));
        Assert.Equal(original, await File.ReadAllBytesAsync(source, token));
        long left = GgufCatalog.Size(installed);
        Directory.Delete(manifest);
        var retried = await imports.ImportAsync(source, null, token);
        Assert.Equal(model.Id, retried.Id);
        Assert.Single(imports.List());
        Assert.True(left == -1, $"failed import left {left} bytes without a list entry");
    }

    [Theory(Explicit = true)]
    [InlineData(true)]
    [InlineData(false)]
    public async Task Reimport_restores_the_selected_file_after_a_local_copy_error(bool sameLength)
    {
        var token = TestContext.Current.CancellationToken;
        using var box = new ModelSandbox();
        var imports = new ImportedModels(box.Root);
        string source = Source("whisper-3-0.gguf");
        var original = await File.ReadAllBytesAsync(source, token);
        var first = await imports.ImportAsync(source, null, token);
        string installed = GgufCatalog.FilePath(box.Root, first);
        // A restore put the previous version of the file in the models directory.
        var previous = await File.ReadAllBytesAsync(Source("whisper-2-0.gguf"), token);
        Assert.Equal(original.Length, previous.Length);
        Assert.False(original.AsSpan().SequenceEqual(previous));
        await File.WriteAllBytesAsync(installed, sameLength ? previous : previous[..^1], token);
        var retried = await imports.ImportAsync(source, null, token);
        Assert.Equal(first.Id, retried.Id);
        Assert.Equal(first.Id, Assert.Single(imports.List()).Id);
        Assert.Equal(original, await File.ReadAllBytesAsync(source, token));
        var actual = await File.ReadAllBytesAsync(installed, token);
        Assert.True(actual.AsSpan().SequenceEqual(original), $"re-import succeeded but the local copy still has GGUF version {actual[4]}");
    }

    [Fact(Explicit = true)]
    public async Task Removing_one_of_two_same_named_imports_preserves_the_other_and_both_sources()
    {
        var token = TestContext.Current.CancellationToken;
        using var box = new ModelSandbox();
        var imports = new ImportedModels(box.Root);
        var a = Source("whisper-2-1.gguf");
        var b = Source("whisper-3-1.gguf");
        var first = await imports.ImportAsync(a, null, token);
        var second = await imports.ImportAsync(b, null, token);
        Assert.Equal(first.DisplayName, second.DisplayName);
        Assert.NotEqual(first.Id, second.Id);
        var saved = LocalModels.Choose(new SettingsSnapshot(), first);
        await imports.RemoveAsync(first, token);
        Assert.Equal(second.Id, Assert.Single(imports.List()).Id);
        Assert.Null(LocalModels.Chosen(saved.TranscriptionProvider, saved, imports.List(), "en"));
        Assert.True(File.Exists(a) && File.Exists(b));
        await GgufCatalog.ValidateAsync(GgufCatalog.FilePath(box.Root, second), second, token);
    }
}
