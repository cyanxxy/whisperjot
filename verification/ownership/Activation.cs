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

using System.Collections.Concurrent;
using System.Runtime.InteropServices;
using WhisperJot.Core.Identity;

// AppInstance and single-instance WinUI startup, Microsoft Learn,
// reviewed 2026-12-26. These adapters never run WinRT or register a scheme.
internal static class WinRT
{
    internal static class ComWrappersSupport { internal static void InitializeComWrappers() { } }
}
internal static class AppFolders { internal static bool IsPackaged { get; set; } }
internal static class WhisperJotServices
{
    internal static AppIdentity LoadIdentity() => AppIdentity.Parse(File.ReadAllBytes(Path.Combine(AppContext.BaseDirectory, "identity.json")));
}
internal static class ActivationRegistrationManager
{
    internal static int Registrations, Removals;
    internal static bool Refuse;

    private static void Try()
    {
        if (Refuse) { throw new UnauthorizedAccessException("fixture"); }
    }

    internal static void RegisterForProtocolActivation(string scheme, string icon, string display, string path)
    {
        Try();
        Registrations++;
    }
    internal static void UnregisterForProtocolActivation(string scheme, string path)
    {
        Try();
        Removals++;
    }
}
internal enum ExtendedActivationKind { Launch, Protocol }
internal sealed record IProtocolActivatedEventArgs(Uri Uri);
internal sealed record AppActivationArguments(ExtendedActivationKind Kind, object? Data);

internal sealed class AppInstance(AppActivationArguments first, bool mine)
{
    internal static AppInstance Owner = null!, Current = null!;
    internal event Action<object, AppActivationArguments>? Activated;
    internal bool IsCurrent => mine && ReferenceEquals(this, Current);
    internal uint ProcessId => 17;
    internal static AppInstance GetCurrent() => Current;
    internal AppActivationArguments GetActivatedEventArgs() => first;
    internal static AppInstance FindOrRegisterForKey(string key)
    {
        if (key != "main") { throw new InvalidOperationException(key); }
        if (Owner == Current && ActivatedAtRegistration is { } item)
        {
            ActivatedAtRegistration = null;
            Task.Run(() => Owner.Activated?.Invoke(Owner, item)).GetAwaiter().GetResult();
        }
        return Owner;
    }
    internal static AppActivationArguments? ActivatedAtRegistration;
    internal ValueTask RedirectActivationToAsync(AppActivationArguments item)
    {
        Activated?.Invoke(this, item);
        return ValueTask.CompletedTask;
    }
}

internal static class InstanceRedirect
{
    internal static int Foregrounds;
    internal static void AllowForeground(uint processId)
    {
        if (processId != 17) { throw new InvalidOperationException(); }
        Foregrounds++;
    }
    internal static void WaitPumpingCom(Task work) => work.GetAwaiter().GetResult();
}

internal static class Application
{
    internal static int Starts;
    internal static void Start(Action<object> callback) { Starts++; callback(new object()); }
}

internal sealed class DispatcherQueueSynchronizationContext : SynchronizationContext
{
    internal DispatcherQueueSynchronizationContext(DispatcherQueue queue) { }
}

internal sealed class DispatcherQueue
{
    internal static DispatcherQueue Active = new();
    private readonly Queue<Action> _work = new();
    internal static DispatcherQueue GetForCurrentThread() => Active;
    internal bool TryEnqueue(Action callback) { _work.Enqueue(callback); return true; }
    internal void Deliver()
    {
        while (_work.TryDequeue(out var callback)) { callback(); }
    }
}

internal sealed record NavigationViewItem(string Tag);
internal sealed class NavigationView
{
    internal NavigationViewItem? SelectedItem { get; set; }
    internal IEnumerable<NavigationViewItem> MenuItems => MainWindow.Tags.Select(tag => new NavigationViewItem(tag));
    internal IEnumerable<NavigationViewItem> FooterMenuItems => [];
}

internal sealed class MainWindow
{
    internal static readonly string[] Tags = [/* tags */];
    private readonly Dictionary<string, string> _factories = Tags.ToDictionary(tag => tag, StringComparer.OrdinalIgnoreCase);
    private readonly NavigationView Navigation = new();
    internal string? Selected => Navigation.SelectedItem?.Tag;
    internal string LastSettingsPage => Selected ?? "general";
    internal object? RestoredBounds => null;
    internal event Action<object, object>? Closed;
    internal void Close() => Closed?.Invoke(this, this);
    internal int Activations { get; private set; }
    internal void Activate() => Activations++;
    internal MainWindow(object services, string log, object? bounds) { ShowPage("history"); }
    /* show page */
}

internal sealed class Services
{
    internal Services Settings => this;
    internal Services Current => this;
    internal bool HasCompletedOnboarding { get; set; } = true;
    internal string LogFile => "unused";
}

internal sealed class App
{
    internal static App Latest = null!;
    private readonly AppInstance _instance;
    private readonly ActivationQueue _redirects;
    private readonly Services _services = new(), _loggers = new();
    private MainWindow? _main;
    private object? _lastWindowBounds;
    private string _lastSettingsPage = "general";
    internal bool _quitting;
    internal bool Ready;
    internal string? Selected => _main?.Selected;
    internal int Shown => _main?.Activations ?? 0;
    internal void FirstRun() => _services.HasCompletedOnboarding = false;
    private bool HasKey(Services services) => Ready;
    private void CompleteOnboarding() => _services.HasCompletedOnboarding = true;

    internal App(AppInstance instance, ActivationQueue redirects)
    {
        Latest = this;
        _instance = instance;
        _redirects = redirects;
    }
    internal void CompleteStartup()
    {
        var queue = DispatcherQueue.GetForCurrentThread();
        /* initial */
    }
    /* route */
}

/* entry */

internal static class Activation
{
    private static void Require(bool condition, string name)
    {
        if (!condition) { throw new InvalidOperationException(name); }
    }

    private static AppActivationArguments Link(string? page)
    {
        if (page is null) { return new(ExtendedActivationKind.Launch, null); }
        string path = page is "history" or "dictionary" ? page : "settings/" + page;
        return new(ExtendedActivationKind.Protocol, new IProtocolActivatedEventArgs(new Uri($"{Scheme}://{path}")));
    }

    private static readonly string Scheme = WhisperJotServices.LoadIdentity().UrlScheme;

    private static App Start(string? page)
    {
        DispatcherQueue.Active = new DispatcherQueue();
        AppInstance.Owner = AppInstance.Current = new AppInstance(Link(page), true);
        int starts = Application.Starts;
        int redirects = InstanceRedirect.Foregrounds;
        Require(Program.Invoke([]) == 0 && Application.Starts == starts + 1 && InstanceRedirect.Foregrounds == redirects, "primary");
        return App.Latest;
    }

    private static void Redirect(string? page)
    {
        AppInstance.Current = new AppInstance(Link(page), false);
        int starts = Application.Starts;
        int redirects = InstanceRedirect.Foregrounds;
        Require(Program.Invoke([]) == 0 && Application.Starts == starts && InstanceRedirect.Foregrounds == redirects + 1, "redirect");
    }

    internal static bool Check()
    {
        foreach (bool packaged in new[] { false, true })
        foreach (bool fail in new[] { false, true })
        foreach (var command in new[] { "--register-protocol", "--unregister-protocol" })
        {
            AppFolders.IsPackaged = packaged;
            ActivationRegistrationManager.Refuse = fail;
            ActivationRegistrationManager.Registrations = ActivationRegistrationManager.Removals = 0;
            int code = Program.Invoke([command]);
            Require(code == (!packaged && fail ? 1 : 0) && Application.Starts == 0, "maintenance");
            int calls = !packaged && !fail ? 1 : 0;
            Require(ActivationRegistrationManager.Registrations == (command == "--register-protocol" ? calls : 0)
                    && ActivationRegistrationManager.Removals == (command == "--unregister-protocol" ? calls : 0), "registration");
        }

        // The probe controls delivery of the queued event independently of
        // completion of the service startup and reindex work.
        string?[] pages = [null, .. MainWindow.Tags, "unknown"];
        int pairs = 0;
        var errors = new List<string>();
        foreach (var initial in pages)
        foreach (var later in pages)
        foreach (var order in new[] { "RDS", "RSD", "SRD" })
        {
            var app = Start(initial);
            foreach (char step in order)
            {
                if (step == 'S') { app.CompleteStartup(); }
                if (step == 'R') { Redirect(later); }
                if (step == 'D')
                {
                    DispatcherQueue.Active.Deliver();
                    if (order == "RDS") { Require(app.Shown == 0, "redirect before services were ready"); }
                }
            }
            string expected = later ?? initial ?? "history";
            if (expected == "unknown") { expected = "general"; }
            Require(app.Shown == (initial is null ? 1 : 2), "missing or duplicated activation");
            if (app.Selected != expected)
            {
                errors.Add($"{order} {initial} then {later} selected {app.Selected}");
            }
            pairs++;
        }
        AppInstance.ActivatedAtRegistration = Link("privacy");
        var early = Start("history");
        Require(early.Shown == 0, "pre-XAML activation reached a window");
        early.CompleteStartup();
        Require(early.Shown == 2 && early.Selected == "privacy", "redirect during registration");
        var waiting = Start("history");
        Redirect("dictionary");
        Redirect("privacy");
        DispatcherQueue.Active.Deliver();
        Require(waiting.Shown == 0, "early redirects touched an uninitialized service");
        waiting.CompleteStartup();
        Require(waiting.Shown == 3 && waiting.Selected == "privacy", "redirect order");
        var plain = Start(null);
        plain.FirstRun();
        plain.CompleteStartup();
        Require(plain.Shown == 1 && plain.Selected == "transcription", "onboarding");
        foreach (string page in MainWindow.Tags)
        {
            var app = Start(page);
            app.FirstRun();
            app.CompleteStartup();
            Require(app.Selected == page, "first-run link");
            app._quitting = true;
            Redirect("history");
            DispatcherQueue.Active.Deliver();
            Require(app.Shown == 1, "show during quit");
            app = Start(page);
            app.FirstRun();
            app.Ready = true;
            app.CompleteStartup();
            Require(app.Selected == page, "configured first run");
        }
        Console.WriteLine($"Activation: {pairs} schedules, 8 maintenance cases, {MainWindow.Tags.Length} first-run and quit checks");
        if (errors.Count != 0)
        {
            Console.WriteLine($"FAIL Windows activation order: {errors.Count} stale pages, {string.Join(" | ", errors.Take(3))}");
        }
        return errors.Count == 0;
    }
}
