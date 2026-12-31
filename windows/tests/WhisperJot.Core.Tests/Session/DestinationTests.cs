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

using WhisperJot.Core.History;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Network;
using WhisperJot.Core.Presentation;
using WhisperJot.Core.Secrets;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Tests.History;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Session;

public sealed class DestinationTests
{
    private sealed record ResourceDestination(string Original, string Selected, string EndpointId, bool Matches,
        bool LegacyMatches, bool Valid);

    [Fact]
    public void Microsoft_resource_binding_matches_the_Mac()
    {
        static TranscriptionSelection Select(string name) => TranscriptionSelection.Capture(new SettingsSnapshot
        {
            TranscriptionProvider = TranscriptionProvider.Microsoft,
            MicrosoftResource = name,
        });

        var row = new SessionMeta { Id = Guid.Empty, StartedAt = DateTimeOffset.UnixEpoch, Status = SessionStatus.Recording };
        var cases = SharedVectors.Load<ResourceDestination[]>("microsoft-destinations.json");
        Assert.NotEmpty(cases);
        foreach (var sample in cases)
        {
            var bound = row.Bind(Select(sample.Original));
            var selection = Select(sample.Selected);
            Assert.Equal(sample.EndpointId, bound.EndpointId);
            Assert.Equal(sample.Matches, bound.MayGoTo(selection));
            Assert.Equal(sample.LegacyMatches, (bound with { EndpointId = null }).MayGoTo(selection));
            Assert.Equal(sample.Valid, MicrosoftApi.ResourceNameProblem(sample.Selected) is null);
        }
    }

    [Fact]
    public void Selection_failure_ends_warming_and_allows_the_next_press()
    {
        var fail = true;
        using var h = new CoordinatorHarness(currentSelection: () => fail
            ? throw new InvalidOperationException("selection unavailable")
            : TranscriptionSelection.Capture(new SettingsSnapshot()));
        Assert.False(h.Handle(HotkeyIntent.Begin));
        Assert.IsType<DictationState.Failed>(h.State);
        Assert.Contains("Settings", h.Coordinator.CoachingHint, StringComparison.Ordinal);
        Assert.Null(h.Coordinator.ActiveSessionFolder);
        Assert.Equal(0, h.Transcription.Calls);
        fail = false;
        Assert.True(h.Handle(HotkeyIntent.Begin));
        h.Pump();
        Assert.IsType<DictationState.Recording>(h.State);
        h.Handle(HotkeyIntent.Cancel);
        h.Settle();
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task Offline_release_cannot_park_audio_before_the_password_check(bool secure)
    {
        var token = TestContext.Current.CancellationToken;
        var verdict = new TaskCompletionSource<bool>();
        using var h = new CoordinatorHarness(currentProvider: () => TranscriptionProvider.Gemini,
            secureFieldProbe: (_, _) => verdict.Task);
        var network = new FakeNetwork(NetworkStatus.Offline);
        var store = new HistoryStore(new FileLayout(h.Sandbox), time: h.Time);
        h.Coordinator.SessionUpdated += (_, e) => store.IndexIfPresent(e.Meta, e.Folder);
        h.Coordinator.SessionDiscarded += (_, e) => store.Delete(DictationRecord.RecordId(e.SessionId), false);
        using var queue = new RetryQueue(store, h.Transcription, network, () => 7, () => TranscriptionProvider.Gemini, h.Time);
        h.Coordinator.RetryQueue = queue;

        Assert.True(h.Handle(HotkeyIntent.Begin));
        h.Pump();
        var folder = h.Coordinator.ActiveSessionFolder!;
        await File.WriteAllBytesAsync(FileLayout.AudioPcm(folder), new byte[32_000], token);
        h.Handle(HotkeyIntent.Finalize);
        h.WaitUntil(() => h.State is DictationState.Transcribing);
        Assert.IsType<DictationState.Transcribing>(h.State);
        Assert.Equal(0, h.Transcription.Calls);
        Assert.DoesNotContain(h.Updates, meta => meta.Status == SessionStatus.QueuedForRetry);

        verdict.SetResult(secure);
        h.Settle();
        Assert.Equal(0, h.Transcription.Calls);
        Assert.Equal(!secure, Directory.Exists(folder));
        network.Set(NetworkStatus.Online);
        store.Reindex();
        await queue.DrainAsync(cancellationToken: token);
        Assert.Equal(secure ? 0 : 1, h.Transcription.Calls);
        Assert.Null(h.Inserter.InsertedText);
        if (secure)
        {
            Assert.Empty(store.Records());
        }
        else
        {
            Assert.Equal(SessionStatus.Recovered, Assert.Single(store.Records()).Status);
        }
    }

    [Fact]
    public async Task An_unanswered_check_cannot_authorize_upload_on_relaunch()
    {
        var token = TestContext.Current.CancellationToken;
        var verdict = new TaskCompletionSource<bool>();
        using var h = new CoordinatorHarness(currentProvider: () => TranscriptionProvider.Gemini,
            secureFieldProbe: (_, _) => verdict.Task);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        var folder = h.Coordinator.ActiveSessionFolder!;
        await File.WriteAllBytesAsync(FileLayout.AudioPcm(folder), new byte[32_000], token);
        h.Handle(HotkeyIntent.Finalize);
        h.WaitUntil(() => h.State is DictationState.Transcribing);
        h.RunToCompletion(h.Coordinator.PrepareForTerminationAsync);
        verdict.SetResult(false);
        h.Pump();

        var layout = new FileLayout(h.Sandbox);
        var store = new HistoryStore(layout, time: h.Time);
        Assert.Equal(SessionStatus.Cancelled, SessionMetaFile.TryRead(folder)?.Status);
        var scanner = new RecoveryScanner(store, h.Transcription, () => 7, () => TranscriptionProvider.Gemini);
        await scanner.ScanAndRecoverAsync(token);
        using var queue = new RetryQueue(store, h.Transcription, new FakeNetwork(), () => 7, () => TranscriptionProvider.Gemini, h.Time);
        await queue.StartAsync(token);
        Assert.Equal(0, h.Transcription.Calls);
        Assert.True(File.Exists(FileLayout.AudioPcm(folder)));
        var row = DictationRecord.From(SessionMetaFile.TryRead(folder)!, folder);
        h.Transcription.Error = new TranscriptionException(TranscriptionErrorKind.Offline);
        Assert.Equal(RetryOutcome.Offline, await queue.RetrySingleAsync(row, token));
        h.Transcription.Error = null;
        store.Reindex();
        await queue.DrainAsync(cancellationToken: token);
        await queue.DrainAsync(DrainTrigger.Launch, token);
        Assert.Equal(1, h.Transcription.Calls);
        Assert.Equal(SessionStatus.Cancelled, SessionMetaFile.TryRead(folder)?.Status);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task A_complete_reconnect_reply_still_warns_about_missing_input(bool opening)
    {
        var token = TestContext.Current.CancellationToken;
        using var h = new CoordinatorHarness(currentProvider: () => TranscriptionProvider.Gemini);
        var store = new HistoryStore(new FileLayout(h.Sandbox), time: h.Time);
        var network = new FakeNetwork(NetworkStatus.Offline);
        using var queue = new RetryQueue(store, h.Transcription, network, () => 7, () => TranscriptionProvider.Gemini, h.Time);
        h.Coordinator.RetryQueue = queue;
        h.Coordinator.SessionUpdated += (_, e) => store.IndexIfPresent(e.Meta, e.Folder);
        h.Capture.Result = h.Capture.Result with { LostOpeningAudio = opening, GapMarkers = [opening ? 0 : 0.5] };
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        var folder = h.Coordinator.ActiveSessionFolder!;
        await File.WriteAllBytesAsync(FileLayout.AudioPcm(folder), new byte[32_000], token);
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        Assert.Equal(0, h.Transcription.Calls);
        network.Set(NetworkStatus.Online);
        await queue.DrainAsync(cancellationToken: token);
        store.Reindex();
        var row = Assert.Single(store.Records());
        Assert.False(row.IsPartial);
        Assert.Equal(SessionStatus.Recovered, row.Status);
        Assert.Contains("words may be missing", HistoryRowPresenter.For(row, true, h.Time.GetUtcNow()).Status, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void A_late_verdict_cannot_cancel_or_release_the_next_session()
    {
        var first = new TaskCompletionSource<bool>();
        var second = new TaskCompletionSource<bool>();
        var pending = first;
        using var h = new CoordinatorHarness(secureFieldProbe: (_, _) => pending.Task);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Handle(HotkeyIntent.Cancel);
        h.Pump();
        h.Capture = new FakeCapture(h.Time);
        pending = second;
        Assert.True(h.Handle(HotkeyIntent.Begin));
        h.Pump();
        h.Handle(HotkeyIntent.Finalize);
        h.WaitUntil(() => h.State is DictationState.Transcribing);
        first.SetResult(true);
        h.Pump();
        Assert.Equal(0, h.Transcription.Calls);
        Assert.IsType<DictationState.Transcribing>(h.State);
        second.SetResult(false);
        h.Settle();
        Assert.Equal(1, h.Transcription.Calls);
        Assert.Equal("clean", h.Inserter.InsertedText);
    }

    [Fact]
    public void Key_down_binds_the_original_model_and_language_through_delivery()
    {
        var settings = new SettingsSnapshot
        {
            TranscriptionProvider = TranscriptionProvider.OpenRouter,
            ModelOverrides = new Dictionary<string, string>(StringComparer.Ordinal) { ["openRouter"] = "openai/gpt-transcribe" },
            SpokenLanguageCodes = ["fa"],
        };
        using var h = new CoordinatorHarness(currentSelection: () => TranscriptionSelection.Capture(settings));
        Assert.True(h.Handle(HotkeyIntent.Begin));
        var folder = h.Coordinator.ActiveSessionFolder!;
        settings = new SettingsSnapshot();
        h.Pump();
        h.Handle(HotkeyIntent.Finalize);
        h.Settle();
        var choice = Assert.IsType<TranscriptionSelection>(h.Transcription.SeenContext?.Selection);
        Assert.Equal(TranscriptionProvider.OpenRouter, choice.Provider);
        Assert.Equal("openai/gpt-transcribe", choice.ModelId);
        Assert.Equal("fa", Assert.Single(choice.Policy.Languages.Codes));
        Assert.Equal(choice.ModelId, SessionMetaFile.TryRead(folder)?.RequestedModel);
        Assert.Equal("clean", h.Inserter.InsertedText);
    }

    [Fact]
    public void The_saved_target_excludes_the_gateway_and_does_not_expand_tone_permission()
    {
        var settings = new SettingsSnapshot { EndpointOverride = "https://gateway.example/private-path?q=PRIVATE_FIXTURE" };
        using var h = new CoordinatorHarness(currentSelection: () => TranscriptionSelection.Capture(settings));
        h.Handle(HotkeyIntent.Begin);
        var folder = h.Coordinator.ActiveSessionFolder!;
        var saved = Assert.IsType<SessionMeta>(SessionMetaFile.TryRead(folder));
        var contents = File.ReadAllText(FileLayout.MetaJson(folder));
        Assert.DoesNotContain("gateway.example", contents, StringComparison.Ordinal);
        Assert.DoesNotContain("PRIVATE_FIXTURE", contents, StringComparison.Ordinal);
        Assert.False(saved.MayGoTo(TranscriptionSelection.Capture(new SettingsSnapshot())));
        var today = TranscriptionSelection.Capture(settings with { SmartCleanupPass = true });
        Assert.True(saved.MayGoTo(today));
        Assert.True(today.CanClean());
        Assert.False(saved.ForAutomaticRetry(today).CanClean());
        Assert.True(saved.Bind(today).ForAutomaticRetry(today).CanClean());
        var changed = TranscriptionSelection.Capture(new SettingsSnapshot { SmartCleanupPass = true });
        Assert.False(saved.Bind(today).ForAutomaticRetry(changed).CanClean());
    }

    [Fact]
    public void Credential_changes_revoke_only_the_corresponding_sends()
    {
        var settings = new SettingsSnapshot
        {
            TranscriptionProvider = TranscriptionProvider.Microsoft, MicrosoftResource = "original", SmartCleanupPass = true,
        };
        var versions = new long[Enum.GetValues<SecretAccount>().Length];
        TranscriptionSelection Capture() => TranscriptionSelection.Capture(settings,
            currentSettings: () => settings, credentialVersion: account => versions[(int)account]);
        var choice = Capture();
        versions[(int)SecretAccount.Gemini]++;
        Assert.True(choice.IsAuthorized());
        Assert.False(choice.CanClean());
        versions[(int)SecretAccount.Microsoft]++;
        Assert.False(choice.IsAuthorized());
        var next = Capture();
        Assert.True(next.IsAuthorized());
        settings = settings with { MicrosoftResource = "elsewhere" };
        Assert.False(next.IsAuthorized());
    }
}
