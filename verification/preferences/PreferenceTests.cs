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

using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.History;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Session;
using WhisperJot.Core.Secrets;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Tests.Settings;
using WhisperJot.Core.Tests.Session;

namespace PreferenceChecks;

public sealed class PreferenceTests
{
    [Fact]
    public void Settings_do_not_prompt_for_a_new_key_when_credential_access_is_unknown()
    {
        using var root = new Sandbox();
        using var store = root.Open();
        var services = new WhisperJotServices(store);
        Assert.False(services.HasKeyOrUnknown(SecretAccount.Gemini));
        services.RefuseCredentialRead = true;
        Assert.True(services.HasKeyOrUnknown(SecretAccount.Gemini));
        services.RefuseCredentialRead = false;
        Assert.False(services.HasKeyOrUnknown(SecretAccount.Gemini));
        services.HasGemini = true;
        Assert.True(services.HasKeyOrUnknown(SecretAccount.Gemini));
    }

    private sealed class Sandbox : IDisposable
    {
        internal readonly FakeTimeProvider Clock = new();
        internal readonly FileLayout Layout = new(Path.Combine(Path.GetTempPath(), $"jot-pref-{Guid.NewGuid():N}"));
        internal string PathName => Path.Combine(Layout.Root, "settings.json");
        internal SettingsStore Open() => new(Layout, Clock);
        internal Runtime Consumer(SettingsStore store) => new(store, new RetentionPolicy(Layout, Clock));
        internal string SaveAudio(int age, bool transcript = true)
        {
            var meta = new SessionMeta
            {
                Id = Guid.NewGuid(), StartedAt = Clock.GetUtcNow().AddDays(-age),
                Status = transcript ? SessionStatus.Inserted : SessionStatus.Recorded,
                RawTranscript = transcript ? "example" : null,
            };
            var folder = Path.Combine(Layout.RecordingsRoot, meta.Id.ToString("D"));
            Directory.CreateDirectory(folder);
            SessionMetaFile.Write(meta, folder);
            string audio = FileLayout.AudioPcm(folder);
            File.WriteAllBytes(audio, new byte[32]);
            return audio;
        }
        public void Dispose()
        {
            if (Directory.Exists(Layout.Root)) { Directory.Delete(Layout.Root, recursive: true); }
        }
    }

    private static bool[] Values(SettingsSnapshot s) =>
        [s.SoundsEnabled, s.ShowIdleIndicator, s.LearnFromEdits, s.NoiseHandling, s.SpeechGate, s.SmartTranscription, s.SmartCleanupPass];

    [Fact]
    public void Every_switch_reflects_the_saved_choice_and_current_capabilities()
    {
        using var root = new Sandbox();
        using var store = root.Open();
        var services = new WhisperJotServices(store);
        var page = new DictationPage(services);
        int notifications = 0;
        store.Changed += (_, _) => notifications++;
        foreach (var provider in Enum.GetValues<TranscriptionProvider>())
        for (int mask = 0; mask < 128; mask++)
        {
            var chosen = Enumerable.Range(0, 7).Select(i => (mask & 1 << i) != 0).ToArray();
            store.Update(s => s with
            {
                TranscriptionProvider = provider,
                SoundsEnabled = chosen[0], ShowIdleIndicator = chosen[1], LearnFromEdits = chosen[2],
                NoiseHandling = chosen[3], SpeechGate = chosen[4], SmartTranscription = chosen[5],
                SmartCleanupPass = chosen[6],
            });
            int before = notifications;
            for (int cap = 0; cap < 4; cap++)
            {
                services.HasGemini = (cap & 1) != 0;
                services.HasSpeechDetector = (cap & 2) != 0;
                services.RefreshCapabilities();
                page.Drain();
                bool smart = provider is TranscriptionProvider.Gemini or TranscriptionProvider.Microsoft
                    or TranscriptionProvider.ElevenLabs or TranscriptionProvider.Xai;
                bool[] enabled = [true, true, true, true, services.HasSpeechDetector, smart, services.HasGemini];
                Assert.Equal(enabled, page.Switches.Select(t => t.IsEnabled));
                Assert.Equal(chosen.Zip(enabled, (on, available) => on && available), page.Switches.Select(t => t.IsOn));
                Assert.Equal(chosen, Values(store.Current));
                Assert.Equal(before, notifications);
            }
            using var reopened = root.Open();
            Assert.Equal(chosen, Values(reopened.Current));
        }
    }

    [Fact]
    public void Individual_edits_only_change_the_selected_preference()
    {
        using var root = new Sandbox();
        using var store = root.Open();
        var services = new WhisperJotServices(store) { HasGemini = true, HasSpeechDetector = true };
        var page = new DictationPage(services);
        var general = new GeneralPage(services);
        foreach (var key in HotkeyKeyPolicy.All)
        foreach (bool on in new[] { false, true })
        {
            general.HotkeyPicker.SelectedIndex = Array.IndexOf(HotkeyKeyPolicy.All.ToArray(), key);
            general.DoubleTapToggle.IsOn = on;
            general.Drain();
            Assert.Equal(key.HowToUse(), general.HotkeyHelp.Text);
            for (int i = 0; i < 7; i++)
            {
                var old = Values(store.Current);
                old[i] = !old[i];
                page.Switches[i].IsOn = old[i];
                page.Drain();
                using var reopened = root.Open();
                Assert.Equal(key, reopened.Current.HotkeyKey);
                Assert.Equal(on, reopened.Current.DoubleTapLock);
                Assert.Equal(old, Values(reopened.Current));
            }
        }
    }

    [Fact]
    public void Disabled_controls_preserve_user_intent_during_read_recovery()
    {
        var missed = new List<string>();
        foreach (int index in new[] { 4, 5, 6 })
        foreach (bool wanted in new[] { false, true })
        foreach (bool hide in new[] { false, true })
        {
            using var root = new Sandbox();
            using (var seed = root.Open()) { seed.Update(s => s with { LocalModelIdleMinutes = 47 }); }
            SettingsStore store;
            using (Unreadable.Hold(root.PathName))
            {
                store = root.Open();
                var services = new WhisperJotServices(store) { HasGemini = true, HasSpeechDetector = true };
                var page = new DictationPage(services);
                var control = page.Switches[index];
                control.IsOn = !wanted;
                control.IsOn = wanted;
                page.Drain();
                Assert.Equal(wanted, Values(store.Current)[index]);
                if (hide)
                {
                    services.HasGemini = services.HasSpeechDetector = false;
                    store.Update(s => s with { TranscriptionProvider = TranscriptionProvider.OpenAI });
                    services.RefreshCapabilities();
                    page.Drain();
                    Assert.False(control.IsEnabled);
                    Assert.False(control.IsOn);
                }
            }
            using (store)
            {
                store.Update(s => s with { SoundsEnabled = false });
                using var reopened = root.Open();
                Assert.Equal(47, reopened.Current.LocalModelIdleMinutes);
                if (Values(reopened.Current)[index] != wanted) { missed.Add($"index={index} wanted={wanted} hidden={hide}"); }
            }
        }
        Assert.True(missed.Count == 0, $"lost {missed.Count}/12 choices: " + string.Join(" | ", missed));
    }

    [Fact]
    public void Startup_control_reports_acceptance_refusal_and_io_failure()
    {
        using var root = new Sandbox();
        using var store = root.Open();
        foreach (bool initial in new[] { false, true })
        for (int outcome = 0; outcome < 4; outcome++)
        {
            var services = new WhisperJotServices(store);
            var task = services.Startup;
            task.Actual = initial;
            task.Accept = outcome != 1;
            task.RefuseWrite = outcome == 2;
            task.RefuseRead = outcome == 3;
            var general = new GeneralPage(services);
            general.ReadStartup();
            Assert.Equal(!task.RefuseRead, general.StartupToggle.IsEnabled);
            if (task.RefuseRead) { continue; }
            Assert.Equal(initial, general.StartupToggle.IsOn);
            general.StartupToggle.IsOn = !initial;
            Assert.True(general.StartupToggle.IsEnabled);
            Assert.Equal(task.Actual, general.StartupToggle.IsOn);
            Assert.Equal(outcome != 0, general.StartupBar.IsOpen);
        }
    }

    [Fact]
    public void Every_accepted_advanced_form_is_one_persisted_change()
    {
        int split = 0, valid = 0;
        foreach (var provider in Enum.GetValues<TranscriptionProvider>())
        for (int mask = 0; mask < 8; mask++)
        {
            using var root = new Sandbox();
            using var store = root.Open();
            store.Update(s => s with { TranscriptionProvider = provider });
            var page = new AdvancedPage(new WhisperJotServices(store));
            var images = new List<SettingsSnapshot>();
            store.Changed += (_, _) =>
            {
                using var check = root.Open();
                images.Add(check.Current);
            };
            var pinned = provider is not (TranscriptionProvider.Gemini or TranscriptionProvider.Parakeet or TranscriptionProvider.Gguf);
            string model = provider == TranscriptionProvider.OpenRouter ? "studio/version" : "test-model";
            page.TranscribeModelBox.Text = (mask & 1) == 0 ? "test-transcription" : "bad name";
            page.CleanupModelBox.Text = (mask & 2) == 0 ? "test-cleanup" : "bad name";
            page.ServiceModelBox.Text = (mask & 4) == 0 ? model : "bad name";
            page.Apply();
            page.Drain();
            if ((mask & 3) != 0 || (pinned && mask != 0))
            {
                Assert.Empty(images);
                Assert.Equal(InfoBarSeverity.Error, page.ResultBar.Severity);
                continue;
            }
            valid++;
            Assert.Single(images);
            Assert.Equal(InfoBarSeverity.Success, page.ResultBar.Severity);
            Assert.Equal("test-transcription", images[^1].TranscribeModelOverride);
            Assert.Equal("test-cleanup", images[^1].CleanupModelOverride);
            if (pinned)
            {
                Assert.Equal(model, images[^1].ModelOverride(provider));
                if (images.Any(x => x.TranscribeModelOverride == "test-transcription" && x.ModelOverride(provider) != model)) { split++; }
            }
        }
        Assert.True(split == 0, $"split commits: {split}/{valid} accepted forms");
    }

    [Fact]
    public void Refusing_the_only_advanced_write_warns_and_a_retry_saves_every_field()
    {
        using var root = new Sandbox();
        using var store = root.Open();
        store.Update(s => s with { TranscriptionProvider = TranscriptionProvider.OpenAI });
        var page = new AdvancedPage(new WhisperJotServices(store));
        var original = File.ReadAllBytes(root.PathName);
        Directory.CreateDirectory(root.PathName + ".tmp");
        page.TranscribeModelBox.Text = "first";
        page.CleanupModelBox.Text = "second";
        page.ServiceModelBox.Text = "third";
        page.Apply();
        page.Drain();
        Assert.Equal(InfoBarSeverity.Warning, page.ResultBar.Severity);
        Assert.Contains("saving", page.ResultBar.Description, StringComparison.OrdinalIgnoreCase);
        Assert.Equal(original, File.ReadAllBytes(root.PathName));
        Assert.Equal("third", store.Current.ModelOverride(TranscriptionProvider.OpenAI));

        Directory.Delete(root.PathName + ".tmp");
        page.Apply();
        page.Drain();
        Assert.Equal(InfoBarSeverity.Success, page.ResultBar.Severity);
        using var reopened = root.Open();
        Assert.Equal("first", reopened.Current.TranscribeModelOverride);
        Assert.Equal("second", reopened.Current.CleanupModelOverride);
        Assert.Equal("third", reopened.Current.ModelOverride(TranscriptionProvider.OpenAI));
    }

    [Fact]
    public void A_pending_callback_and_sweep_cannot_act_after_shutdown()
    {
        using var root = new Sandbox();
        using var store = root.Open();
        var runtime = root.Consumer(store);
        var original = runtime.Router.Key;
        store.Changed += (_, e) => runtime.Queue(e);
        store.Update(s => s with { AudioRetentionDays = -1 });
        runtime.Flush();
        Assert.Single(runtime.Sweeps);
        store.Update(s => s with { HotkeyKey = HotkeyKey.RightAlt });
        runtime.Stop();
        var audio = root.SaveAudio(0);
        runtime.Flush();
        runtime.Drain();
        Assert.Equal(original, runtime.Router.Key);
        Assert.True(File.Exists(audio));
    }

    [Fact]
    public void Live_settings_agree_with_disk_after_a_delayed_background_notification()
    {
        int lost = 0, erased = 0, stale = 0, total = 0;
        int[] policies = [-1, 0, 1, 7, 30];
        foreach (int previous in policies)
        foreach (int next in policies.Where(d => d != previous))
        foreach (bool delay in new[] { false, true })
        {
            using var root = new Sandbox();
            using var store = root.Open();
            store.Update(s => s with { AudioRetentionDays = previous, SmartCleanupPass = true });
            var runtime = root.Consumer(store);
            var events = new List<SettingsChangedEventArgs>();
            store.Changed += (_, e) => events.Add(e);
            // The automatic cleanup downgrade is allowed off the UI thread.
            // Pause that publisher after persistence, before delivery to the
            // runtime. Do not reorder any posts already in the hook queue.
            store.SetSmartCleanupPass(false);
            if (!delay) { runtime.Apply(events[0]); }
            var general = new GeneralPage(new WhisperJotServices(store));
            general.HotkeyPicker.SelectedIndex = 1;
            general.DoubleTapToggle.IsOn = true;
            store.Update(s => s with { AudioRetentionDays = next });
            Assert.Equal(4, events.Count);
            foreach (var e in events.Skip(1)) { runtime.Apply(e); }
            runtime.Drain();
            if (delay) { runtime.Apply(events[0]); }
            general.Drain();
            using var read = root.Open();
            Assert.Equal(next, read.Current.AudioRetentionDays);
            Assert.Equal(HotkeyKeyPolicy.All[1], read.Current.HotkeyKey);
            Assert.True(read.Current.DoubleTapLock);
            Assert.False(read.Current.SmartCleanupPass);
            Assert.True(general.DoubleTapToggle.IsOn);
            Assert.Equal(1, general.HotkeyPicker.SelectedIndex);
            if (runtime.Days != next) { stale++; }
            if (runtime.Router.Key != read.Current.HotkeyKey || !runtime.Router.DoubleTapLockEnabled) { lost++; }

            // Create the recording after the user chose the new policy and
            // after every sweep originally scheduled by that choice ran.
            var file = root.SaveAudio(0);
            var untranscribed = root.SaveAudio(0, transcript: false);
            runtime.Drain();
            if (next >= 0 && !File.Exists(file)) { erased++; }
            Assert.True(File.Exists(untranscribed));
            total++;
        }
        Assert.True(stale == 0 && lost == 0 && erased == 0,
            $"of {total}: retention stale={stale}, hotkeys stale={lost}, new audio deleted={erased}");
    }

    [Fact]
    public void Pending_lock_must_still_match_the_enabled_key_on_the_second_press()
    {
        int wrongKey = 0, disabled = 0, controls = 0;
        foreach (var before in HotkeyKeyPolicy.All)
        foreach (var after in HotkeyKeyPolicy.All)
        foreach (bool enabled in new[] { false, true })
        {
            using var root = new Sandbox();
            using var store = root.Open();
            store.Update(s => s with { HotkeyKey = before, DoubleTapLock = true });
            var runtime = root.Consumer(store);
            var general = new GeneralPage(new WhisperJotServices(store));
            store.Changed += (_, e) => runtime.Apply(e);
            using var h = new CoordinatorHarness();
            HotkeyEffects Input(bool down, int ms)
            {
                var now = TimeSpan.FromMilliseconds(ms);
                h.Elapse(now - runtime.Now);
                runtime.Now = now;
                var effect = runtime.Edge(down);
                if (effect.Intent is { } intent) { h.Handle(intent, effect.Press); h.Pump(); }
                return effect;
            }
            Input(true, 0);
            Assert.Equal(TimeSpan.FromMilliseconds(500), Input(false, 125).ArmTimer);
            runtime.Now = TimeSpan.FromMilliseconds(250);
            h.Elapse(TimeSpan.FromMilliseconds(125));
            general.HotkeyPicker.SelectedIndex = Array.IndexOf(HotkeyKeyPolicy.All.ToArray(), after);
            general.DoubleTapToggle.IsOn = enabled;
            general.Drain();
            Assert.Equal(after, runtime.Router.Key);
            Assert.Equal(enabled, runtime.Router.DoubleTapLockEnabled);
            foreach (var effect in runtime.Emissions)
            {
                if (effect.Intent is { } intent) { h.Handle(intent, effect.Press); h.Pump(); }
            }
            Input(true, 375);
            Input(false, 875);
            bool locked = h.State is DictationState.Recording { Locked: true };
            if (enabled && before == after) { Assert.True(locked); controls++; }
            else if (locked && !enabled) { disabled++; }
            else if (locked) { wrongKey++; }
            h.Handle(HotkeyIntent.Cancel);
            h.Settle();
        }
        Assert.Equal(7, controls);
        Assert.True(wrongKey == 0 && disabled == 0, $"locked after key change={wrongKey}, after disable={disabled}");
    }

    [Fact]
    public void Queued_sweeps_cannot_remove_audio_created_under_a_later_policy()
    {
        int[] policies = [-1, 0, 1, 7, 30];
        int lost = 0, cases = 0;
        foreach (int earlier in policies)
        foreach (int newer in policies.Where(d => d != earlier))
        for (int order = 0; order < 3; order++)
        {
            using var root = new Sandbox();
            using var store = root.Open();
            store.Update(s => s with { AudioRetentionDays = 99 });
            var runtime = root.Consumer(store);
            store.Changed += (_, e) => runtime.Apply(e);
            store.Update(s => s with { AudioRetentionDays = earlier });
            if (order == 0) { runtime.Drain(); }
            store.Update(s => s with { AudioRetentionDays = newer });
            Assert.Equal(newer, runtime.Days);
            var audio = root.SaveAudio(0);
            var onlyCopy = root.SaveAudio(0, transcript: false);
            if (order == 2) { runtime.Sweeps.Enqueue(runtime.Sweeps.Dequeue()); }
            runtime.Drain();
            Assert.True(File.Exists(onlyCopy));
            Assert.Equal("example", SessionMetaFile.TryRead(Path.GetDirectoryName(audio)!)?.RawTranscript);
            if (File.Exists(audio) != (newer >= 0)) { lost++; }
            cases++;
        }
        Assert.True(lost == 0, $"delayed sweep: {lost}/{cases} diverged from the policy at creation");
    }

    [Fact]
    public async Task A_late_cleanup_downgrade_cannot_undo_a_completed_retention_choice()
    {
        var wrong = new List<int>();
        foreach (int days in new[] { 0, 1, 7, 30 })
        {
            using var root = new Sandbox();
            using var store = root.Open();
            store.Update(s => s with { AudioRetentionDays = -1, SmartCleanupPass = true });
            var runtime = root.Consumer(store);
            using var resume = new ManualResetEventSlim();
            var paused = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var token = TestContext.Current.CancellationToken;
            // Pause the worker between the store's return from Persist and
            // delivery to WhisperJotServices. Neither writer holds the file gate.
            store.Changed += (_, e) =>
            {
                if (e.Settings.AudioRetentionDays != -1) { return; }
                paused.TrySetResult();
                if (!resume.Wait(TimeSpan.FromSeconds(10), token)) { throw new TimeoutException("release worker"); }
            };
            store.Changed += (_, e) => runtime.Apply(e);
            var page = new RetentionPickerPage(new WhisperJotServices(store));
            var worker = Task.Run(() => store.SetSmartCleanupPass(false), token);
            try
            {
                await paused.Task.WaitAsync(TimeSpan.FromSeconds(10), token);
                page.Choose(days);
                runtime.Drain();
                Assert.Equal(days, runtime.Days);
            }
            finally
            {
                resume.Set();
                await worker;
            }
            using var reopened = root.Open();
            Assert.Equal(days, reopened.Current.AudioRetentionDays);
            Assert.False(reopened.Current.SmartCleanupPass);
            var recording = root.SaveAudio(0);
            runtime.Drain();
            if (!File.Exists(recording)) { wrong.Add(days); }
        }
        Assert.True(wrong.Count == 0, "after overlapping callbacks, deleted audio at days " + string.Join(", ", wrong));
    }

    [Fact]
    public void Applied_advanced_form_survives_reopen_when_the_last_write_is_refused()
    {
        int lost = 0;
        foreach (var provider in Enum.GetValues<TranscriptionProvider>().Where(p =>
                     p != TranscriptionProvider.Gemini && !p.RunsOnThisPc()))
        {
            using var root = new Sandbox();
            using var store = root.Open();
            store.Update(s => s with { TranscriptionProvider = provider });
            var page = new AdvancedPage(new WhisperJotServices(store));
            // Force only the second atomic replacement to fail. The temporary
            // name is inside this test's data folder. The first file stays readable.
            store.Changed += (_, _) => Directory.CreateDirectory(root.PathName + ".tmp");
            string model = provider == TranscriptionProvider.OpenRouter ? "studio/version" : "test-model";
            page.TranscribeModelBox.Text = "test-transcription";
            page.CleanupModelBox.Text = "test-cleanup";
            page.ServiceModelBox.Text = model;
            page.Apply();
            page.Drain();
            using var reopened = root.Open();
            Assert.Equal("test-transcription", reopened.Current.TranscribeModelOverride);
            Assert.Equal("test-cleanup", reopened.Current.CleanupModelOverride);
            if (page.ResultBar.Severity == InfoBarSeverity.Success && reopened.Current.ModelOverride(provider) != model)
            {
                lost++;
            }
        }
        Assert.True(lost == 0, $"Applied confirmations missing the selected model on reopen: {lost}");
    }
}
