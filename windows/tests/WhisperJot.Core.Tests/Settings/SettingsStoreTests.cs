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
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Secrets;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Tests.History;
using WhisperJot.Core.Tests.Transcription;

namespace WhisperJot.Core.Tests.Settings;

public sealed class SettingsStoreTests : IDisposable
{
    private readonly TempLayout _temp = new();
    private readonly FakeTimeProvider _clock = new(new DateTimeOffset(2026, 10, 1, 9, 0, 0, TimeSpan.Zero));

    private string SettingsPath => Path.Combine(_temp.Layout.Root, "settings.json");

    public void Dispose() => _temp.Dispose();

    private SettingsStore Open() => new(_temp.Layout, _clock);

    [Fact]
    public void A_fresh_install_has_the_documented_defaults()
    {
        using var store = Open();
        var s = store.Current;

        Assert.Equal(TranscriptionProvider.Gemini, s.TranscriptionProvider);
        Assert.Equal(new FormattingPolicy(NativeSmart: true, CleanupPass: false), s.FormattingPolicy);
        Assert.Equal(HotkeyKey.RightControl, s.HotkeyKey);
        Assert.Equal(7, s.AudioRetentionDays);
        Assert.False(s.DoubleTapLock);
        Assert.True(s.ShowIdleIndicator);
        Assert.True(s.SoundsEnabled);
        Assert.True(s.LearnFromEdits);
        Assert.False(File.Exists(SettingsPath), "reading defaults must not write a file");
    }

    [Theory]
    [InlineData("\"spokenLanguages\":null")]
    [InlineData("\"spokenLanguages\":[null]")]
    [InlineData("\"microsoftResource\":null")]
    [InlineData("\"modelOverrides\":null")]
    [InlineData("\"dictationLanguage\":null")]
    [InlineData("\"gateTrips\":null")]
    public void Invalid_selection_fields_block_startup_without_replacing_preferences(string field)
    {
        var json = "{\"transcriptionProvider\":\"openAI\"," + field + "}";
        File.WriteAllText(SettingsPath, json);
        using var store = Open();
        Assert.False(store.TryLoadSettings());
        Assert.Equal(json, File.ReadAllText(SettingsPath));
        File.WriteAllText(SettingsPath, """{"transcriptionProvider":"openAI"}""");
        Assert.True(store.TryLoadSettings());
        Assert.Equal(TranscriptionProvider.OpenAI, store.Current.TranscriptionProvider);
    }

    [Fact]
    public void Changes_persist_and_announce_themselves()
    {
        using (var store = Open())
        {
            SettingsSnapshot? announced = null;
            store.Changed += (_, e) => announced = e.Settings;

            store.Update(s => s with { SoundsEnabled = false, HotkeyKey = HotkeyKey.RightAlt, TranscriptionProvider = TranscriptionProvider.OpenAI });

            Assert.NotNull(announced);
            Assert.False(announced.SoundsEnabled);
        }
        using var reopened = Open();
        Assert.False(reopened.Current.SoundsEnabled);
        Assert.Equal(HotkeyKey.RightAlt, reopened.Current.HotkeyKey);
        Assert.Equal(TranscriptionProvider.OpenAI, reopened.Current.TranscriptionProvider);
        Assert.Contains("\"openAI\"", File.ReadAllText(SettingsPath), StringComparison.Ordinal);
        Assert.False(File.Exists(SettingsPath + ".tmp"));
    }

    [Fact]
    public void A_refused_save_can_be_retried_without_another_change_notification()
    {
        using var store = Open();
        var announcements = 0;
        store.Changed += (_, _) => announcements++;
        Directory.CreateDirectory(SettingsPath + ".tmp");
        Assert.False(store.UpdateAndSave(s => s with { CleanupModelOverride = "test-model" }));
        Assert.False(File.Exists(SettingsPath));
        Assert.Equal("test-model", store.Current.CleanupModelOverride);
        Directory.Delete(SettingsPath + ".tmp");
        Assert.True(store.UpdateAndSave(s => s));
        Assert.Equal(1, announcements);
        using var reopened = Open();
        Assert.Equal("test-model", reopened.Current.CleanupModelOverride);
    }

    [Fact]
    public void A_no_op_update_neither_writes_nor_announces()
    {
        using var store = Open();
        var changes = 0;
        store.Changed += (_, _) => changes++;
        store.Update(s => s);
        Assert.Equal(0, changes);
        Assert.False(File.Exists(SettingsPath));
    }

    [Fact]
    public void Unknown_hotkeys_fall_back_without_changing_the_provider()
    {
        Directory.CreateDirectory(_temp.Layout.Root);
        File.WriteAllText(SettingsPath, """{"transcriptionProvider":"gemini","hotkeyKey":"leftFoot","soundsEnabled":false,"brandNewSetting":42}""");

        using var store = Open();

        Assert.Equal(TranscriptionProvider.Gemini, store.Current.TranscriptionProvider);
        Assert.Equal(HotkeyKeyPolicy.Default, store.Current.HotkeyKey);
        Assert.False(store.Current.SoundsEnabled, "known keys still load");
    }

    [Theory]
    [InlineData("{ not json")]
    [InlineData("null")]
    [InlineData("{}")]
    [InlineData("""{"transcriptionProvider":"parakeet","soundsEnabled":}""")]
    [InlineData("""{"transcriptionProvider":"someday"}""")]
    [InlineData("""{"transcriptionProvider":null}""")]
    public void An_unusable_provider_blocks_startup_across_relaunches(string document)
    {
        Directory.CreateDirectory(_temp.Layout.Root);
        File.WriteAllText(SettingsPath, document);
        for (var launch = 0; launch < 2; launch++)
        {
            using var store = Open();
            Assert.False(store.TryLoadSettings());
            store.Update(s => s with { SoundsEnabled = false });
            Assert.Equal(document, File.ReadAllText(SettingsPath));
        }
        File.WriteAllText(SettingsPath, """{"transcriptionProvider":"parakeet"}""");
        using var repaired = Open();
        Assert.True(repaired.TryLoadSettings());
        Assert.Equal(TranscriptionProvider.Parakeet, repaired.Current.TranscriptionProvider);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task Startup_waits_for_a_temporary_lock_but_never_uses_a_placeholder(bool unlock)
    {
        using (var seed = Open())
        {
            seed.Update(s => s with { TranscriptionProvider = TranscriptionProvider.Parakeet });
        }
        using var hold = Unreadable.Hold(SettingsPath);
        using var store = Open();
        var pending = store.WaitForSettingsAsync(TestContext.Current.CancellationToken);
        Assert.False(pending.IsCompleted);
        if (unlock)
        {
            hold.Dispose();
        }
        Assert.Equal(unlock, await Clock.DriveAsync(pending, _clock, TimeSpan.FromMilliseconds(250)));
        if (unlock)
        {
            Assert.Equal(TranscriptionProvider.Parakeet, store.Current.TranscriptionProvider);
        }
    }

    [Fact]
    public void A_file_that_cannot_be_read_is_never_written_over()
    {
        using (var first = Open())
        {
            first.Update(s => s with { SoundsEnabled = false, AudioRetentionDays = 30 });
        }
        var saved = File.ReadAllText(SettingsPath);

        using (Unreadable.Hold(SettingsPath))
        {
            using var store = Open();
            Assert.True(store.Current.SoundsEnabled, "defaults stand in while the file is held");

            store.Update(s => s with { ShowIdleIndicator = false });

            Assert.False(store.Current.ShowIdleIndicator, "the change still applies to this run");
        }
        Assert.Equal(saved, File.ReadAllText(SettingsPath));
    }

    [Fact]
    public void A_file_readable_again_by_the_next_change_gets_the_change_on_top_of_it()
    {
        using (var first = Open())
        {
            first.Update(s => s with { SoundsEnabled = false });
        }
        SettingsStore store;
        using (Unreadable.Hold(SettingsPath))
        {
            store = Open();
        }
        using (store)
        {
            store.Update(s => s with { ShowIdleIndicator = false });

            Assert.False(store.Current.SoundsEnabled, "the saved value came back");
            Assert.False(store.Current.ShowIdleIndicator);
        }
        using var reopened = Open();
        Assert.False(reopened.Current.SoundsEnabled);
        Assert.False(reopened.Current.ShowIdleIndicator);
    }

    [Fact]
    public void A_change_made_while_the_file_was_unreadable_is_kept_once_it_reads()
    {
        using (var first = Open())
        {
            first.Update(s => s with { SoundsEnabled = false });
        }
        SettingsStore store;
        using (Unreadable.Hold(SettingsPath))
        {
            store = Open();
            store.Update(s => s with { AudioRetentionDays = 7 });
        }
        using (store)
        {
            store.Update(s => s with { ShowIdleIndicator = false });

            Assert.Equal(7, store.Current.AudioRetentionDays);
        }
        using var reopened = Open();
        Assert.False(reopened.Current.SoundsEnabled, "the file's own value");
        Assert.Equal(7, reopened.Current.AudioRetentionDays); // the change made while it was held
        Assert.False(reopened.Current.ShowIdleIndicator, "the change that found it readable");
    }

    [Fact]
    public void Gate_trips_count_within_24_hours_and_re_enabling_clears_them()
    {
        using var store = Open();
        store.SetSmartCleanupPass(true);
        var changes = 0;
        store.Changed += (_, _) => changes++;

        Assert.Equal(1, store.RecordGateTrip());
        _clock.Advance(TimeSpan.FromHours(23));
        Assert.Equal(2, store.RecordGateTrip());
        _clock.Advance(TimeSpan.FromHours(2));
        Assert.Equal(2, store.RecordGateTrip());
        Assert.Equal(0, changes);

        store.SetSmartCleanupPass(false);
        Assert.Equal(2, store.Current.GateTrips.Count);
        store.SetSmartCleanupPass(true);
        Assert.Empty(store.Current.GateTrips);
        Assert.Equal(2, changes);
    }

    [Fact]
    public void Model_overrides_are_per_service()
    {
        using var store = Open();
        store.SetModelOverride(TranscriptionProvider.Gemini, "  gemini-next  ");
        store.SetModelOverride(TranscriptionProvider.OpenAI, "gpt-transcribe-2");
        store.SetModelOverride(TranscriptionProvider.Parakeet, "ignored");

        Assert.Equal("gemini-next", store.Current.ModelOverride(TranscriptionProvider.Gemini));
        Assert.Equal("gpt-transcribe-2", store.Current.ModelOverride(TranscriptionProvider.OpenAI));
        Assert.Null(store.Current.ModelOverride(TranscriptionProvider.Parakeet));
        Assert.Null(store.Current.ModelOverride(TranscriptionProvider.Xai));

        store.SetModelOverride(TranscriptionProvider.OpenAI, " ");
        Assert.Null(store.Current.ModelOverride(TranscriptionProvider.OpenAI));
    }

    [Theory]
    [InlineData("https://proxy.example.com", true)]
    [InlineData("http://localhost:8080", false)] // the key would travel in clear text
    [InlineData("  https://trimmed.example  ", true)]
    [InlineData("ftp://example.com", false)]
    [InlineData("not a url", false)]
    [InlineData("", false)]
    [InlineData(null, false)]
    public void The_endpoint_override_is_used_only_when_it_is_https_to_a_real_host(string? raw, bool usable)
    {
        Assert.Equal(usable, new SettingsSnapshot { EndpointOverride = raw }.UsableEndpoint is not null);
    }

    [Fact]
    public void Concurrent_updates_are_never_lost()
    {
        using var store = Open();
        Parallel.For(0, 200, i => store.Update(s => s with
        {
            ModelOverrides = new Dictionary<string, string>(s.ModelOverrides) { [$"k{i}"] = "v" },
        }));

        Assert.Equal(200, store.Current.ModelOverrides.Count);
        using var reopened = Open();
        Assert.Equal(200, reopened.Current.ModelOverrides.Count);
    }

    /// Only the on-device service needs no key. A cloud service left out of the
    /// mapping reads as "no key needed", so dictation starts and then 401s.
    [Fact]
    public void Every_cloud_service_knows_which_key_it_needs()
    {
        Assert.All(
            Enum.GetValues<TranscriptionProvider>(),
            p => Assert.Equal(p.RunsOnThisPc(), p.SecretAccount() is null));
        Assert.True(TranscriptionProvider.Parakeet.RunsOnThisPc() && TranscriptionProvider.Gguf.RunsOnThisPc());
        Assert.Equal(SecretAccount.OpenAI, TranscriptionProvider.OpenAI.SecretAccount());
    }
}
