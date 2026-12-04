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
    private static readonly string[] SettingsTags = [GeneralTag, "dictation", "transcription", "privacy", "advanced"];

    private readonly Dictionary<string, Func<UserControl>> _factories;
    private readonly Dictionary<string, UserControl> _pages = new(StringComparer.OrdinalIgnoreCase);
    /// <summary>The page in view, if it wants to hear about it.</summary>
    private IWindowPage? _current;

    /// <param name="services">The app's services.</param>
    /// <param name="logFile">The log the Advanced page opens.</param>
    /// <param name="bounds">Where the window sat when it was last closed, in screen pixels; null for the default size.</param>
    public MainWindow(WhisperJotServices services, string logFile, RectInt32? bounds = null)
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
        SetUpFrame(bounds);
        Activated += OnActivated;
        Closed += OnClosed;
        ShowPage(HistoryTag);
    }

    /// <summary>
    /// Where the window sat while it was neither maximized nor minimized, in
    /// screen pixels; null until it is moved or resized.
    /// </summary>
    public RectInt32? RestoredBounds { get; private set; }

    /// <summary>The settings page last looked at in this window; General until one is.</summary>
    public string LastSettingsPage { get; private set; } = GeneralTag;

    /// <summary>Shows a page by its tag, as whisperjot://settings/NAME names it; an unknown one is General.</summary>
    public void ShowPage(string tag)
    {
        var page = _factories.ContainsKey(tag) ? tag : GeneralTag;
        Navigation.SelectedItem = Navigation.MenuItems.Concat(Navigation.FooterMenuItems)
            .OfType<NavigationViewItem>()
            .First(item => string.Equals((string)item.Tag, page, StringComparison.OrdinalIgnoreCase));
    }

    /// <summary>The window's size, icon and title bar: content runs up under the caption buttons, as in Windows' own apps.</summary>
    private void SetUpFrame(RectInt32? bounds)
    {
        var resources = Application.Current.Resources;
        var scale = OverlayWindow.ScaleFor(WinRT.Interop.WindowNative.GetWindowHandle(this));
        int Pixels(string token) => (int)((double)resources[token] * scale);

        if (bounds is { } last)
        {
            // Back where it was, kept inside a screen that is still there. These are
            // physical pixels, as AppWindow reports them, so nothing is scaled.
            var area = DisplayArea.GetFromRect(last, DisplayAreaFallback.Nearest).WorkArea;
            var width = Math.Min(last.Width, area.Width);
            var height = Math.Min(last.Height, area.Height);
            AppWindow.MoveAndResize(new RectInt32(
                Math.Clamp(last.X, area.X, area.X + area.Width - width),
                Math.Clamp(last.Y, area.Y, area.Y + area.Height - height),
                width,
                height));
        }
        else
        {
            AppWindow.Resize(new SizeInt32(Pixels("JotWindowWidth"), Pixels("JotWindowHeight")));
        }
        AppWindow.Changed += OnAppWindowChanged;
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

    /// <summary>
    /// Remembers where the window sits. Windows App SDK 2.7 has no stable way to
    /// persist a placement (AppWindow.PersistedStateId is experimental, read
    /// 2026-12-04), and a maximized window's own bounds are the screen's, so
    /// only the restored ones are kept.
    /// </summary>
    private void OnAppWindowChanged(AppWindow sender, AppWindowChangedEventArgs args)
    {
        if ((args.DidPositionChange || args.DidSizeChange)
            && sender.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Restored })
        {
            RestoredBounds = new RectInt32(sender.Position.X, sender.Position.Y, sender.Size.Width, sender.Size.Height);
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
        if (Array.IndexOf(SettingsTags, tag) >= 0)
        {
            LastSettingsPage = tag;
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
