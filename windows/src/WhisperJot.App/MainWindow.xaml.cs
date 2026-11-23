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

using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Graphics;
using WhisperJot.App.Pages;
using WhisperJot.Platform.Windows;

namespace WhisperJot.App;

/// <summary>
/// The one app window, with the macOS app's sections: History and the
/// Dictionary, then Settings, then About. A page is built the first time it is
/// shown and kept until the window closes, so a search, a half-typed key and a
/// download survive a look at another page.
/// </summary>
public sealed partial class MainWindow : Window
{
    private const string HistoryTag = "history";
    private const string GeneralTag = "general";

    private readonly Dictionary<string, Func<UserControl>> _factories;
    private readonly Dictionary<string, UserControl> _pages = new(StringComparer.OrdinalIgnoreCase);
    /// <summary>The page in view, if it wants to hear about it.</summary>
    private IWindowPage? _current;

    public MainWindow(WhisperJotServices services, string logFile)
    {
        InitializeComponent();
        _factories = new Dictionary<string, Func<UserControl>>(StringComparer.OrdinalIgnoreCase)
        {
            [HistoryTag] = () => new HistoryPage(services),
            ["dictionary"] = () => new DictionaryPage(services, WinRT.Interop.WindowNative.GetWindowHandle(this)),
            [GeneralTag] = () => new GeneralPage(services),
            ["dictation"] = () => new DictationPage(services),
            ["transcription"] = () => new TranscriptionPage(services, WinRT.Interop.WindowNative.GetWindowHandle(this)),
            ["privacy"] = () => new PrivacyPage(services),
            ["advanced"] = () => new AdvancedPage(services, logFile),
            ["about"] = () => new AboutPage(services),
        };
        Title = services.Identity.DisplayName;
        TitleText.Text = services.Identity.DisplayName;
        SetUpFrame();
        Activated += OnActivated;
        Closed += OnClosed;
        ShowPage(HistoryTag);
    }

    /// <summary>Shows a page by its tag, as whisperjot://settings/NAME names it; an unknown one is General.</summary>
    public void ShowPage(string tag)
    {
        var page = _factories.ContainsKey(tag) ? tag : GeneralTag;
        Navigation.SelectedItem = Navigation.MenuItems.Concat(Navigation.FooterMenuItems)
            .OfType<NavigationViewItem>()
            .First(item => string.Equals((string)item.Tag, page, StringComparison.OrdinalIgnoreCase));
    }

    /// <summary>The window's size, icon and title bar: content runs up under the caption buttons, as in Windows' own apps.</summary>
    private void SetUpFrame()
    {
        var resources = Application.Current.Resources;
        var scale = OverlayWindow.ScaleFor(WinRT.Interop.WindowNative.GetWindowHandle(this));
        int Pixels(string token) => (int)((double)resources[token] * scale);

        AppWindow.Resize(new SizeInt32(Pixels("JotWindowWidth"), Pixels("JotWindowHeight")));
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = Pixels("JotWindowMinWidth");
            presenter.PreferredMinimumHeight = Pixels("JotWindowMinHeight");
        }
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico"));
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(AppTitleBar);
        if (AppWindowTitleBar.IsCustomizationSupported())
        {
            // Throws unless the content already extends into the title bar (Title bar customization, read 2026-11-23).
            AppWindow.TitleBar.PreferredHeightOption = TitleBarHeightOption.Tall;
        }
    }

    /// <summary>Leaves the caption buttons their room: their size is in physical pixels, the grid's in effective ones.</summary>
    private void OnTitleBarSizeChanged(object sender, SizeChangedEventArgs e)
    {
        var scale = AppTitleBar.XamlRoot.RasterizationScale;
        LeftInset.Width = new GridLength(AppWindow.TitleBar.LeftInset / scale);
        RightInset.Width = new GridLength(AppWindow.TitleBar.RightInset / scale);
    }

    private void OnNavigationChanged(NavigationView sender, NavigationViewSelectionChangedEventArgs args)
    {
        if ((args.SelectedItem as NavigationViewItem)?.Tag is not string tag || !_factories.TryGetValue(tag, out var create))
        {
            return;
        }
        if (!_pages.TryGetValue(tag, out var page))
        {
            page = create();
            _pages[tag] = page;
        }
        PageHost.Child = page;
        _current = page as IWindowPage;
        _current?.OnShown();
    }

    /// <summary>The title dims while another window is active. Coming back, what Windows itself can change (starting at sign-in) is read again.</summary>
    private void OnActivated(object sender, WindowActivatedEventArgs args)
    {
        var active = args.WindowActivationState != WindowActivationState.Deactivated;
        TitleContent.Opacity = active ? 1 : (double)Application.Current.Resources["JotInactiveTitleOpacity"];
        if (active)
        {
            _current?.OnShown();
        }
    }

    private void OnClosed(object sender, WindowEventArgs args)
    {
        foreach (var page in _pages.Values.OfType<IWindowPage>())
        {
            page.OnClosed();
        }
        _current = null;
        _pages.Clear();
    }
}
