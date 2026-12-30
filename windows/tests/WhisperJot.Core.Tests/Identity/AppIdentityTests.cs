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

using System.Text;
using WhisperJot.Core.Identity;
using WhisperJot.Core.Secrets;

namespace WhisperJot.Core.Tests.Identity;

public sealed class AppIdentityTests
{
    /// <summary>shared/identity.json, found by walking up from the test binary to the repo root.</summary>
    private static byte[] SharedIdentity()
    {
        for (var dir = new DirectoryInfo(AppContext.BaseDirectory); dir is not null; dir = dir.Parent)
        {
            var candidate = Path.Combine(dir.FullName, "shared", "identity.json");
            if (File.Exists(candidate))
            {
                return File.ReadAllBytes(candidate);
            }
        }
        throw new FileNotFoundException("shared/identity.json not found above the test binary.");
    }

    [Fact]
    public void The_shared_identity_matches_the_macOS_project()
    {
        var identity = AppIdentity.Parse(SharedIdentity());
        var yml = File.ReadAllText(FindUp(Path.Combine("macos", "project.yml")));

        Assert.Contains($"CFBundleDisplayName: {identity.DisplayName}", yml, StringComparison.Ordinal);
        Assert.Contains($"PRODUCT_BUNDLE_IDENTIFIER: {identity.AppId}", yml, StringComparison.Ordinal);
        Assert.Contains($"JotStorageFolder: {identity.StorageFolderName}", yml, StringComparison.Ordinal);
        Assert.Contains($"JotKeychainService: {identity.SecretStoreService}", yml, StringComparison.Ordinal);
        Assert.Contains($"CFBundleURLSchemes: [{identity.UrlScheme}]", yml, StringComparison.Ordinal);
    }

    [Fact]
    public void The_shared_identity_matches_the_Windows_package()
    {
        var identity = AppIdentity.Parse(SharedIdentity());
        var manifest = System.Xml.Linq.XDocument.Load(
            FindUp(Path.Combine("windows", "src", "WhisperJot.App", "Package.appxmanifest")));
        System.Xml.Linq.XNamespace foundation = "http://schemas.microsoft.com/appx/manifest/foundation/windows10";
        System.Xml.Linq.XNamespace uap = "http://schemas.microsoft.com/appx/manifest/uap/windows10";

        Assert.Equal(identity.AppId, (string?)manifest.Descendants(foundation + "Identity").Single().Attribute("Name"));
        Assert.Equal(identity.DisplayName, manifest.Descendants(foundation + "DisplayName").Single().Value);
        Assert.Equal(identity.DisplayName, (string?)manifest.Descendants(uap + "VisualElements").Single().Attribute("DisplayName"));
        Assert.Equal(identity.UrlScheme, (string?)manifest.Descendants(uap + "Protocol").Single().Attribute("Name"));
    }

    [Theory]
    [InlineData("GridView", "ServicePicker")]
    [InlineData("ListView", "LocalPicker")]
    public void Moving_focus_does_not_change_the_transcription_destination(string control, string name)
    {
        var page = System.Xml.Linq.XDocument.Load(
            FindUp(Path.Combine("windows", "src", "WhisperJot.App", "Pages", "TranscriptionPage.xaml")));
        System.Xml.Linq.XNamespace ui = "http://schemas.microsoft.com/winfx/2006/xaml/presentation";
        System.Xml.Linq.XNamespace x = "http://schemas.microsoft.com/winfx/2006/xaml";
        var picker = page.Descendants(ui + control).Single(e => (string?)e.Attribute(x + "Name") == name);
        Assert.Equal("Single", (string?)picker.Attribute("SelectionMode"));
        Assert.Equal("False", (string?)picker.Attribute("SingleSelectionFollowsFocus"));
        Assert.Null(picker.Attribute("SelectionFollowsFocus"));
    }

    [Fact]
    public void The_language_picker_binds_names_without_reflection()
    {
        var page = System.Xml.Linq.XDocument.Load(
            FindUp(Path.Combine("windows", "src", "WhisperJot.App", "Pages", "TranscriptionPage.xaml")));
        System.Xml.Linq.XNamespace ui = "http://schemas.microsoft.com/winfx/2006/xaml/presentation";
        System.Xml.Linq.XNamespace x = "http://schemas.microsoft.com/winfx/2006/xaml";
        var list = page.Descendants(ui + "ListView").Single(e => (string?)e.Attribute(x + "Name") == "SpokenList");
        var template = list.Descendants(ui + "DataTemplate").Single();
        Assert.Equal("speech:SpokenLanguage", (string?)template.Attribute(x + "DataType"));
        Assert.Equal("{x:Bind Name}", (string?)template.Descendants(ui + "TextBlock").Single().Attribute("Text"));
    }

    [Fact]
    public void The_shared_identity_matches_the_Windows_installer()
    {
        var identity = AppIdentity.Parse(SharedIdentity());
        var iss = File.ReadAllText(FindUp(Path.Combine("windows", "installer", "WhisperJot.iss")));
        var props = System.Xml.Linq.XDocument.Load(FindUp(Path.Combine("windows", "Directory.Build.props")));
        var minVersion = props.Descendants("WindowsMinVersion").Single().Value.Trim();
        var minVersionThreePart = minVersion.EndsWith(".0", StringComparison.Ordinal) ? minVersion[..^2] : minVersion;

        Assert.Contains($"AppId={identity.AppId}", iss, StringComparison.Ordinal);
        Assert.Contains($"AppName={identity.DisplayName}", iss, StringComparison.Ordinal);
        Assert.Contains($"MinVersion={minVersionThreePart}", iss, StringComparison.Ordinal);
        Assert.Contains($"Run\"; ValueName: \"{identity.DisplayName}\"; Flags: dontcreatekey uninsdeletevalue", iss, StringComparison.Ordinal);

        var manifest = System.Xml.Linq.XDocument.Load(
            FindUp(Path.Combine("windows", "src", "WhisperJot.App", "Package.appxmanifest")));
        var families = manifest.Descendants().Where(element => element.Name.LocalName == "TargetDeviceFamily").ToList();
        Assert.Equal(["Windows.Universal", "Windows.Desktop"], families.Select(family => (string?)family.Attribute("Name")));
        Assert.All(families, family => Assert.Equal(minVersion, (string?)family.Attribute("MinVersion")));
    }

    [Fact]
    public void The_app_version_matches_across_macOS_and_Windows()
    {
        var yml = File.ReadAllText(FindUp(Path.Combine("macos", "project.yml")));
        var macMatch = System.Text.RegularExpressions.Regex.Match(yml, @"MARKETING_VERSION:\s*""([^""]+)""");
        Assert.True(macMatch.Success, "MARKETING_VERSION not found in macos/project.yml");
        var macVersion = macMatch.Groups[1].Value;

        var props = System.Xml.Linq.XDocument.Load(FindUp(Path.Combine("windows", "Directory.Build.props")));
        var winVersion = props.Descendants("Version").Single().Value.Trim();
        Assert.Equal(macVersion, winVersion);

        var manifest = System.Xml.Linq.XDocument.Load(
            FindUp(Path.Combine("windows", "src", "WhisperJot.App", "Package.appxmanifest")));
        System.Xml.Linq.XNamespace foundation = "http://schemas.microsoft.com/appx/manifest/foundation/windows10";
        var appxVersion = (string?)manifest.Descendants(foundation + "Identity").Single().Attribute("Version");
        Assert.Equal($"{macVersion}.0", appxVersion);

        var iss = File.ReadAllText(FindUp(Path.Combine("windows", "installer", "WhisperJot.iss")));
        Assert.Contains($"#define AppVersion \"{macVersion}\"", iss, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData("""{"appId":"a","storageFolderName":"b","secretStoreService":"c","urlScheme":"d"}""")]
    [InlineData("""{"displayName":" ","appId":"a","storageFolderName":"b","secretStoreService":"c","urlScheme":"d"}""")]
    [InlineData("not json")]
    [InlineData("null")]
    public void An_incomplete_identity_fails_loudly(string json)
    {
        Assert.Throws<InvalidDataException>(() => AppIdentity.Parse(Encoding.UTF8.GetBytes(json)));
    }

    [Fact]
    public void Optional_links_may_be_absent()
    {
        var identity = AppIdentity.Parse("""{"displayName":"Jot","appId":"a","storageFolderName":"Jot","secretStoreService":"s","urlScheme":"jot","repositoryUrl":"nope"}"""u8);
        Assert.Null(identity.RepositoryUrl);
        Assert.Null(identity.Creator);
    }

    [Fact]
    public void The_in_memory_secret_store_announces_changes()
    {
        var store = new InMemorySecretStore();
        var changed = new List<SecretAccount>();
        store.Changed += (_, e) => changed.Add(e.Account);

        store.Save(SecretAccount.OpenAI, "sk-test");
        Assert.True(store.Has(SecretAccount.OpenAI));
        Assert.Equal("sk-test", store.Read(SecretAccount.OpenAI));
        Assert.True(store.Delete(SecretAccount.OpenAI));
        Assert.False(store.Delete(SecretAccount.OpenAI));
        Assert.False(store.Has(SecretAccount.OpenAI));
        Assert.Equal([SecretAccount.OpenAI, SecretAccount.OpenAI], changed);
        Assert.Throws<ArgumentException>(() => store.Save(SecretAccount.Gemini, ""));
    }

    private static string FindUp(string relative)
    {
        for (var dir = new DirectoryInfo(AppContext.BaseDirectory); dir is not null; dir = dir.Parent)
        {
            var candidate = Path.Combine(dir.FullName, relative);
            if (File.Exists(candidate))
            {
                return candidate;
            }
        }
        throw new FileNotFoundException($"{relative} not found above the test binary.");
    }
}
