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

using System.Globalization;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace WhisperJot.Core.Transcription.Gguf;

/// <summary>What an imported model is, saved beside its copy.</summary>
/// <param name="Id">Its id: <c>custom-</c> and the start of its digest.</param>
/// <param name="Name">What Settings calls it.</param>
/// <param name="Architecture">Its family.</param>
/// <param name="Languages">The languages its file declares; empty when it declares none.</param>
/// <param name="License">The licence its file names.</param>
/// <param name="Bytes">Its size.</param>
/// <param name="Sha256">Its digest, lowercase hex.</param>
public sealed record ImportedModelManifest(
    string Id, string Name, string Architecture, IReadOnlyList<string> Languages, string License, long Bytes, string Sha256);

/// <summary>
/// GGUF files the user brings: copied into the models folder, checked from their
/// header alone, and offered like any other model. Nothing is downloaded and
/// the original is left where it was.
/// </summary>
public sealed class ImportedModels
{
    /// <summary>
    /// The families the runtime transcribes with, as Hex allows them for
    /// imports (<c>custom_models.rs</c> at ae1cdf7, MIT, read 2026-11-23).
    /// </summary>
    internal static readonly IReadOnlyDictionary<string, string> Families = new Dictionary<string, string>(StringComparer.Ordinal)
    {
        ["parakeet"] = "Parakeet",
        ["whisper"] = "Whisper",
        ["qwen3_asr"] = "Qwen3-ASR",
        ["cohere_asr"] = "Cohere Transcribe",
        ["sensevoice"] = "SenseVoice",
        ["gigaam"] = "GigaAM",
    };

    private const int CopyBuffer = 1 << 20;
    private const int IdDigits = 16;
    private const int MaxName = 64;

    private readonly string _directory;

    /// <summary>The imports under <paramref name="root"/>.</summary>
    public ImportedModels(FileLayoutRoot root)
    {
        _directory = GgufCatalog.Directory(root);
    }

    /// <summary>Every import whose file is whole, by name. A manifest that cannot be read is skipped, never deleted.</summary>
    public IReadOnlyList<GgufModel> List()
    {
        if (!Directory.Exists(_directory))
        {
            return [];
        }
        var models = new List<GgufModel>();
        foreach (var path in Directory.EnumerateFiles(_directory, "custom-*.json"))
        {
            if (Read(path) is { } manifest && GgufCatalog.Size(FileOf(manifest.Id)) == manifest.Bytes)
            {
                models.Add(Model(manifest));
            }
        }
        return [.. models.OrderBy(model => model.DisplayName, StringComparer.CurrentCultureIgnoreCase)];
    }

    /// <summary>Copies a file in. The same file again is the same model.</summary>
    /// <param name="source">The file the user picked.</param>
    /// <param name="progress">From 0 to 1.</param>
    /// <param name="cancellationToken">Stops the copy and removes what it wrote.</param>
    /// <exception cref="GgufInstallException">It is not a model this app can run, or could not be copied; the message is for the user.</exception>
    public async Task<GgufModel> ImportAsync(string source, IProgress<double>? progress, CancellationToken cancellationToken)
    {
        var fileName = Path.GetFileName(source);
        var temporary = Path.Combine(_directory, $"import-{Guid.NewGuid():N}.partial");
        try
        {
            var header = ReadHeader(source, fileName);
            Directory.CreateDirectory(_directory);
            var (bytes, sha256) = await CopyAsync(source, temporary, progress, cancellationToken).ConfigureAwait(false);
            var manifest = new ImportedModelManifest(
                $"custom-{sha256[..IdDigits]}", NameFor(header, fileName), header.Architecture!, header.Languages,
                header.License ?? "", bytes, sha256);
            if (GgufCatalog.Size(FileOf(manifest.Id)) != bytes)
            {
                // Not replaced when it is already here: it may be loaded, and is the same file.
                File.Move(temporary, FileOf(manifest.Id), overwrite: true);
            }
            // Last: a manifest only ever describes a file that is whole.
            await File.WriteAllTextAsync(
                ManifestOf(manifest.Id),
                JsonSerializer.Serialize(manifest, ImportedModelJsonContext.Default.ImportedModelManifest),
                cancellationToken).ConfigureAwait(false);
            return Model(manifest);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            throw new GgufInstallException($"{fileName} couldn't be copied: {e.Message}", e);
        }
        finally
        {
            DeleteQuietly(temporary);
        }
    }

    /// <summary>Removes an import. The caller must have unloaded it first.</summary>
    /// <exception cref="IOException">The file is still in use.</exception>
    public void Remove(GgufModel model)
    {
        ArgumentNullException.ThrowIfNull(model);
        File.Delete(FileOf(model.Id));
        File.Delete(ManifestOf(model.Id));
    }

    private static GgufHeader ReadHeader(string source, string fileName)
    {
        GgufHeader header;
        try
        {
            using var stream = File.OpenRead(source);
            header = GgufHeader.Read(stream);
        }
        catch (InvalidDataException e)
        {
            throw new GgufInstallException($"{fileName} can't be used: {e.Message}.", e);
        }
        if (header.Architecture is not { } architecture || !Families.ContainsKey(architecture))
        {
            throw new GgufInstallException(
                $"{fileName} can't be used: it is {(header.Architecture is { } other ? $"a {other} model" : "a model that doesn't say what it is")}, "
                + $"and this app runs {string.Join(", ", Families.Values)}.");
        }
        return header;
    }

    private static async Task<(long Bytes, string Sha256)> CopyAsync(
        string source, string destination, IProgress<double>? progress, CancellationToken cancellationToken)
    {
        await using var input = File.OpenRead(source);
        await using var output = new FileStream(destination, FileMode.CreateNew, FileAccess.Write, FileShare.None, CopyBuffer, useAsync: true);
        using var digest = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        var buffer = new byte[CopyBuffer];
        long copied = 0;
        int read;
        while ((read = await input.ReadAsync(buffer, cancellationToken).ConfigureAwait(false)) > 0)
        {
            digest.AppendData(buffer, 0, read);
            await output.WriteAsync(buffer.AsMemory(0, read), cancellationToken).ConfigureAwait(false);
            copied += read;
            progress?.Report((double)copied / Math.Max(copied, input.Length));
        }
        return (copied, Convert.ToHexStringLower(digest.GetHashAndReset()));
    }

    private static string NameFor(GgufHeader header, string fileName)
    {
        var name = header.Name is { Length: > 0 } given ? given : Path.GetFileNameWithoutExtension(fileName);
        name = new string([.. name.Where(c => !char.IsControl(c))]).Trim();
        if (name.Length == 0)
        {
            return Families[header.Architecture!];
        }
        // By text element, so a cut never leaves half a character.
        var elements = new StringInfo(name);
        return elements.LengthInTextElements <= MaxName ? name : elements.SubstringByTextElements(0, MaxName);
    }

    private static GgufModel Model(ImportedModelManifest manifest) => new(
        manifest.Id, manifest.Name, $"Imported · {Families.GetValueOrDefault(manifest.Architecture, manifest.Architecture)}",
        Repository: "", Revision: "", FileName: FileName(manifest.Id), manifest.Bytes, manifest.Sha256,
        manifest.Architecture, manifest.Languages, manifest.License);

    private static ImportedModelManifest? Read(string path)
    {
        try
        {
            var manifest = JsonSerializer.Deserialize(File.ReadAllText(path), ImportedModelJsonContext.Default.ImportedModelManifest);
            // The id is a file name: only ever the one the file is called by.
            return manifest is { } read && string.Equals(read.Id, Path.GetFileNameWithoutExtension(path), StringComparison.Ordinal) ? read : null;
        }
        catch (Exception e) when (e is JsonException or IOException or UnauthorizedAccessException)
        {
            return null;
        }
    }

    private static string FileName(string id) => $"{id}.gguf";

    private string FileOf(string id) => Path.Combine(_directory, FileName(id));

    private string ManifestOf(string id) => Path.Combine(_directory, $"{id}.json");

    private static void DeleteQuietly(string path)
    {
        try
        {
            File.Delete(path);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // A leftover partial copy; nothing lists or loads it.
        }
    }
}

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase, WriteIndented = true)]
[JsonSerializable(typeof(ImportedModelManifest))]
internal sealed partial class ImportedModelJsonContext : JsonSerializerContext;
