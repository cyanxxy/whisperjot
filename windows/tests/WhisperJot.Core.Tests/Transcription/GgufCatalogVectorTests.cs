// Copyright 2026 Google LLC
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
/// The GGUF catalog against the macOS app's, through
/// <c>shared/vectors/gguf-catalog.json</c>. Both apps download from these
/// exact files; a pin that drifted would have one platform fetching a model
/// the other has never run, and the user finding out as a digest mismatch
/// after a gigabyte.
/// </summary>
public sealed class GgufCatalogVectorTests
{
    private sealed record Entry(
        string Id,
        string Repository,
        string Revision,
        string FileName,
        long Bytes,
        string Sha256,
        string Architecture,
        IReadOnlyList<string> Languages,
        string Licence);

    private sealed record Vector(IReadOnlyList<Entry> Models);

    [Fact]
    public void CatalogMatchesTheSwiftOracle()
    {
        var vector = SharedVectors.Load<Vector>("gguf-catalog.json");

        Assert.Equal(vector.Models.Count, GgufCatalog.All.Count);
        foreach (var (expected, actual) in vector.Models.Zip(GgufCatalog.All))
        {
            Assert.Equal(expected.Id, actual.Id);
            Assert.Equal(expected.Repository, actual.Repository);
            Assert.Equal(expected.Revision, actual.Revision);
            Assert.Equal(expected.FileName, actual.FileName);
            Assert.Equal(expected.Bytes, actual.Bytes);
            Assert.Equal(expected.Sha256, actual.Sha256);
            Assert.Equal(expected.Architecture, actual.Architecture);
            Assert.Equal(expected.Languages, actual.Languages);
            Assert.Equal(expected.Licence, actual.Licence);
        }
    }

    /// <summary>
    /// The URL is built from the pinned revision, so a model cannot quietly
    /// become whatever the branch points at today.
    /// </summary>
    [Fact]
    public void DownloadUriCarriesThePinnedRevision()
    {
        foreach (var model in GgufCatalog.All)
        {
            var uri = model.DownloadUri.ToString();
            Assert.Contains($"/resolve/{model.Revision}/", uri, StringComparison.Ordinal);
            Assert.EndsWith(model.FileName, uri, StringComparison.Ordinal);
        }
    }
}
