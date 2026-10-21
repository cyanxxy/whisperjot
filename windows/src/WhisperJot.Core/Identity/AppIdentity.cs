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

using System.Text.Json;
using System.Text.Json.Serialization;

namespace WhisperJot.Core.Identity;

/// <summary>
/// Who this build is: its name, ids, data folder and links. Everything the UI
/// or storage needs to say "WhisperJot" comes from here, never from a literal,
/// so a fork renames the app by editing shared/identity.json alone (the macOS
/// app reads the same values from project.yml → Info.plist).
/// </summary>
/// <param name="DisplayName">The name in chrome: tray tooltip, About, window titles.</param>
/// <param name="AppId">Reverse-DNS id: MSIX identity, single-instance mutex, AppUserModelID.</param>
/// <param name="StorageFolderName">The data folder's name under the local app-data root.</param>
/// <param name="SecretStoreService">The prefix every stored API key's target name carries.</param>
/// <param name="UrlScheme">The deep-link scheme (<c>whisperjot://settings</c>).</param>
/// <param name="RepositoryUrl">The source repository the About page links to.</param>
/// <param name="Creator">
/// Who About credits when the build is someone's own take on Jot; null credits Jot's author.
/// </param>
/// <param name="CreatorUrl">Where the creator credit links.</param>
[System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1054:URI-like parameters should not be strings",
    Justification = "UrlScheme is a scheme name (\"whisperjot\"), not a URI.")]
[System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1056:URI-like properties should not be strings",
    Justification = "UrlScheme is a scheme name (\"whisperjot\"), not a URI.")]
public sealed record AppIdentity(
    string DisplayName,
    string AppId,
    string StorageFolderName,
    string SecretStoreService,
    string UrlScheme,
    Uri? RepositoryUrl = null,
    string? Creator = null,
    Uri? CreatorUrl = null)
{
    /// <summary>
    /// Reads an identity document (the shape of shared/identity.json). Throws
    /// <see cref="InvalidDataException"/> when a required value is missing:
    /// a build with no name or data folder must fail loudly, not run as "".
    /// </summary>
    public static AppIdentity Parse(ReadOnlySpan<byte> utf8Json)
    {
        IdentityDocument? document;
        try
        {
            document = JsonSerializer.Deserialize(utf8Json, IdentityJsonContext.Default.IdentityDocument);
        }
        catch (JsonException e)
        {
            throw new InvalidDataException("The identity document is not valid JSON.", e);
        }
        if (document is null)
        {
            throw new InvalidDataException("The identity document is empty.");
        }

        return new AppIdentity(
            DisplayName: Required(document.DisplayName, "displayName"),
            AppId: Required(document.AppId, "appId"),
            StorageFolderName: Required(document.StorageFolderName, "storageFolderName"),
            SecretStoreService: Required(document.SecretStoreService, "secretStoreService"),
            UrlScheme: Required(document.UrlScheme, "urlScheme"),
            RepositoryUrl: OptionalUri(document.RepositoryUrl),
            Creator: string.IsNullOrWhiteSpace(document.Creator) ? null : document.Creator,
            CreatorUrl: OptionalUri(document.CreatorUrl));
    }

    private static string Required(string? value, string key) =>
        string.IsNullOrWhiteSpace(value)
            ? throw new InvalidDataException($"The identity document has no \"{key}\".")
            : value;

    private static Uri? OptionalUri(string? value) =>
        Uri.TryCreate(value, UriKind.Absolute, out var uri) ? uri : null;
}

/// <summary>The on-disk shape of shared/identity.json.</summary>
internal sealed record IdentityDocument(
    string? DisplayName,
    string? AppId,
    string? StorageFolderName,
    string? SecretStoreService,
    string? UrlScheme,
    string? RepositoryUrl,
    string? Creator,
    string? CreatorUrl);

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase)]
[JsonSerializable(typeof(IdentityDocument))]
internal sealed partial class IdentityJsonContext : JsonSerializerContext;
