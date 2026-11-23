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

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using WhisperJot.Core.Identity;
using WhisperJot.Platform.Windows;

namespace WhisperJot.App.Pages;

/// <summary>Who made this, what version it is, and where to go next.</summary>
public sealed partial class AboutPage : UserControl
{
    public AboutPage(WhisperJotServices services)
    {
        InitializeComponent();
        Show(services.Identity);
        Loaded += (_, _) => Motion.Pop(Logo);
    }

    private void Show(AppIdentity identity)
    {
        NameText.Text = identity.DisplayName;
        VersionText.Text = $"Version {AppVersion()}";
        CreatorLink.Content = identity.Creator ?? "Ammaar Reshi";
        CreatorLink.NavigateUri = identity.Creator is null ? new Uri("https://x.com/ammaar") : identity.CreatorUrl;
        // Apache 2.0 derivative: the original stays credited.
        BasedOnPanel.Visibility = identity.Creator is null ? Visibility.Collapsed : Visibility.Visible;
        if (identity.RepositoryUrl is { } repository)
        {
            // Appended, not resolved: new Uri(base, "issues") would drop the repository's own name.
            var root = repository.AbsoluteUri.TrimEnd('/');
            SourceLink.NavigateUri = repository;
            PrivacyLink.NavigateUri = new Uri($"{root}/blob/main/docs/PRIVACY.md");
            IssuesLink.NavigateUri = new Uri($"{root}/issues");
        }
        LicenseText.Text = identity.Creator is null
            ? "Open source under the Apache License 2.0. This is not an officially supported Google product."
            : "Open source under the Apache License 2.0.";
    }

    private static string AppVersion()
    {
        if (AppFolders.IsPackaged)
        {
            var version = global::Windows.ApplicationModel.Package.Current.Id.Version;
            return $"{version.Major}.{version.Minor}.{version.Build}";
        }
        return typeof(AboutPage).Assembly.GetName().Version?.ToString(3) ?? "?";
    }
}
