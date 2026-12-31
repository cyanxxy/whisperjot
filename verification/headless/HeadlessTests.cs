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
using WhisperJot.Core.Secrets;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Transcription.Gguf;
using WhisperJot.Platform.Windows;

public sealed class HeadlessTests
{
    [Theory]
    [InlineData("""{"transcriptionProvider":"parakeet","soundsEnabled":}""")]
    [InlineData("""{"transcriptionProvider":"future-local-service"}""")]
    public void Unusable_settings_never_authorize_an_available_Gemini_key(string contents)
    {
        using var run = new Scenario();
        run.Available.Add(SecretAccount.Gemini);
        var path = Path.Combine(run.Layout.Root, "settings.json");
        File.WriteAllText(path, contents);
        Assert.Equal(1, run.Run());
        Assert.False(run.Created);
        Assert.False(run.Started);
        Assert.Empty(run.Requests);
        Assert.Contains("settings.json", run.Errors.ToString(), StringComparison.Ordinal);
        Assert.Equal(contents, File.ReadAllText(path));
        using var next = DataFolderLock.TryAcquire(run.Layout);
        Assert.NotNull(next);
    }

    [Fact]
    public void Only_the_requested_service_can_authorize_startup()
    {
        var cases = File.ReadAllLines(Path.Combine(AppContext.BaseDirectory, "admission.txt"));
        Assert.Equal(176, cases.Distinct().Count());
        var failures = new List<string>();
        foreach (var line in cases)
        {
            var fields = line.Split(' ');
            var provider = Enum.Parse<TranscriptionProvider>(fields[0]);
            var verbose = bool.Parse(fields[1]);
            var mask = int.Parse(fields[2], System.Globalization.CultureInfo.InvariantCulture);
            var ready = bool.Parse(fields[3]);
            using var run = new Scenario { Runtime = (mask & 4) != 0, Installed = (mask & 8) != 0 };
            using (var settings = new SettingsStore(run.Layout, run.Clock))
            {
                settings.Update(s => s with { TranscriptionProvider = provider, MicrosoftResource = (mask & 8) != 0 ? "fixture" : "" });
            }
            if ((mask & 1) != 0) { run.Available.Add(SecretAccount.Gemini); }
            if ((mask & 2) != 0) { run.Available.Add(SecretAccount.OpenAI); }
            if ((mask & 4) != 0 && provider.SecretAccount() is { } account) { run.Available.Add(account); }
            int code = run.Run(verbose ? ["--verbose"] : []);
            if (!ready && provider is TranscriptionProvider.Gemini or TranscriptionProvider.OpenAI)
            {
                Assert.Contains($"whisperjot-headless key {provider.StableId().ToLowerInvariant()}", run.Errors.ToString(), StringComparison.Ordinal);
            }
            Assert.Equal(verbose, run.Errors.ToString().Contains("dbug Crash", StringComparison.Ordinal));
            if (run.Started)
            {
                Assert.Equal(provider, run.Chosen);
                Assert.Equal(ready, run.Ready);
                if (provider.RunsOnThisPc() && !run.Runtime) { Assert.Empty(run.Requests); }
                else { Assert.Equal([provider], run.Requests); }
                Assert.Equal(ready ? "spoken" : null, run.Inserter.InsertedText);
                var saved = SessionMetaFile.TryRead(run.Folder!)!;
                Assert.Equal(provider.StableId(), saved.Provider);
                Assert.Equal(ready ? SessionStatus.Inserted : SessionStatus.Failed, saved.Status);
            }
            if (run.Started != ready || code != (ready ? 0 : 1))
            {
                failures.Add($"{provider} mask={mask}, verbose={verbose}, ready={ready}, started={run.Started}, code={code}");
            }
        }
        Assert.True(failures.Count == 0, $"{failures.Count} of {cases.Length}. " + string.Join(" | ", failures.Take(4)));
    }

    [Fact]
    public void Credential_failures_are_reported_without_starting_or_printing_private_details()
    {
        foreach (var command in new string[][] { [], ["key", "gemini"] })
        {
            using var run = new Scenario { RefuseCredentials = true, Typed = "fixture\r" };
            Assert.Equal(1, run.Run(command));
            Assert.False(run.Started);
            Assert.Null(run.Saved);
            Assert.Contains("Credential Manager", run.Errors.ToString(), StringComparison.Ordinal);
            Assert.DoesNotContain("private detail", run.Errors.ToString(), StringComparison.Ordinal);
        }
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void Quit_closes_admission_and_keeps_a_held_recording(bool inlineInterrupt)
    {
        var orders = File.ReadAllLines(Path.Combine(AppContext.BaseDirectory, "schedules.txt"));
        Assert.Equal(12, orders.Distinct().Count());
        var failures = new List<string>();
        foreach (string order in orders)
        {
            using var run = new Scenario { Timeline = order, InlineInterrupt = inlineInterrupt };
            run.Available.Add(SecretAccount.Gemini);
            Assert.Equal(0, run.Run());
            Assert.Equal(order.IndexOf('Q') > order.IndexOf('S'), run.DrainStarted);
            if (!run.DrainStarted) { Assert.False(run.Prewarmed); }
            string expected = order.IndexOf('Q') < order.IndexOf('H') ? "idle"
                : order.IndexOf('Q') < order.IndexOf('U') ? "recorded" : "inserted";
            string actual = "idle";
            if (run.Accepted == true)
            {
                var meta = SessionMetaFile.TryRead(run.Folder!)!;
                Assert.Equal(1, run.Capture.StopCount);
                Assert.True(File.ReadAllBytes(FileLayout.AudioPcm(run.Folder!)).SequenceEqual(Enumerable.Repeat((byte)7, 32_000)));
                Assert.True(meta.Status is SessionStatus.Recorded or SessionStatus.Inserted);
                bool inserted = meta.Status == SessionStatus.Inserted;
                Assert.Equal(inserted ? 1 : 0, run.Requests.Count);
                Assert.Equal(inserted ? "spoken" : null, run.Inserter.InsertedText);
                actual = inserted ? "inserted" : "recorded";
            }
            else
            {
                Assert.False(run.Capture.Started);
                Assert.Empty(run.Requests);
            }
            if (actual != expected)
            {
                failures.Add($"{order} expected {expected}, observed {actual}, requests={run.Requests.Count}");
            }
        }
        Assert.True(failures.Count == 0, string.Join(" | ", failures));
    }

    private static void CheckSaved(Scenario run)
    {
        var meta = SessionMetaFile.TryRead(run.Folder!)!;
        Assert.Equal(1, run.Capture.StopCount);
        Assert.True(File.ReadAllBytes(FileLayout.AudioPcm(run.Folder!)).SequenceEqual(Enumerable.Repeat((byte)7, 32_000)));
        Assert.True(meta.Status == SessionStatus.Recorded && run.Requests.Count == 0 && run.Inserter.InsertedText is null,
            $"After Ctrl+C saved={meta.Status}, requests={run.Requests.Count}, inserted={run.Inserter.InsertedText}");
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void A_late_recovery_timeout_cannot_turn_quit_into_a_crash(bool inlineInterrupt)
    {
        using var run = new Scenario { Timeline = "HQS", LateTimeout = true, InlineInterrupt = inlineInterrupt };
        run.Available.Add(SecretAccount.Gemini);
        Assert.Equal(0, run.Run());
        Assert.False(run.DrainStarted);
        CheckSaved(run);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void Repeated_quit_during_the_launch_drain_keeps_the_recording_and_skips_prewarm(bool inlineInterrupt)
    {
        using var run = new Scenario { Timeline = "HS", InterruptDrain = true, InlineInterrupt = inlineInterrupt };
        run.Available.Add(SecretAccount.Gemini);
        Assert.Equal(0, run.Run());
        Assert.True(run.DrainStarted);
        Assert.False(run.Prewarmed);
        CheckSaved(run);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void Held_or_locked_recording_reaches_disk_before_disposal(bool inlineInterrupt)
    {
        foreach (var timing in new[] { "HSQ", "HLSQ", "HQS" })
        {
            using var run = new Scenario { Timeline = timing, InlineInterrupt = inlineInterrupt };
            run.Available.Add(SecretAccount.Gemini);
            Assert.Equal(0, run.Run());
            CheckSaved(run);
            Assert.Contains("Saving any recording", run.Output.ToString(), StringComparison.Ordinal);
        }
    }

    [Fact]
    public void Local_choice_is_exact_and_failed_downloads_leave_settings_alone()
    {
        foreach (var model in LocalModels.BuiltIn.Append(WhisperJotServices.Import))
        {
            foreach (var mode in new[] { "absent", "installed", "download", "refused" })
            {
                if (model.IsImported && mode is "download" or "refused") { continue; }
                using var run = new Scenario
                {
                    Runtime = mode != "absent", Installed = mode == "installed", RefuseDownload = mode == "refused",
                };
                bool success = mode is "installed" or "download";
                Assert.Equal(success ? 0 : 1, run.Run("local", model.Id));
                Assert.Equal(success, run.Started);
                Assert.Equal(mode is "download" or "refused" ? [model.Id] : Array.Empty<string>(), run.Downloads);
                using var settings = new SettingsStore(run.Layout, run.Clock);
                if (success)
                {
                    var provider = ParakeetModel.All.Contains(model) ? TranscriptionProvider.Parakeet : TranscriptionProvider.Gguf;
                    Assert.Equal([provider], run.Requests);
                    Assert.Equal("spoken", run.Inserter.InsertedText);
                    Assert.Equal(model.Id, run.Model);
                    Assert.Equal(provider, settings.Current.TranscriptionProvider);
                    Assert.Equal(model.Id, LocalModels.Chosen(provider, settings.Current, [WhisperJotServices.Import], "en")?.Id);
                }
                else
                {
                    Assert.Empty(run.Requests);
                    Assert.Equal(TranscriptionProvider.Gemini, settings.Current.TranscriptionProvider);
                }
            }
        }
        using var alias = new Scenario { Runtime = true };
        Assert.Equal(0, alias.Run("parakeet"));
        Assert.Equal(ParakeetModel.V3.Id, alias.Model);
    }

    [Fact]
    public void List_and_unknown_model_have_no_side_effects()
    {
        foreach (bool unknown in new[] { false, true })
        {
            using var run = new Scenario { Runtime = true };
            Assert.Equal(unknown ? 2 : 0, run.Run(unknown ? ["local", "missing"] : ["local"]));
            Assert.False(run.Started);
            Assert.Empty(run.Downloads);
            var ids = run.Output.ToString().Split('\n', StringSplitOptions.RemoveEmptyEntries)
                .Select(s => s.Split(' ')[0]).ToList();
            var expected = LocalModels.BuiltIn.Append(WhisperJotServices.Import).Select(m => m.Id).ToList();
            Assert.Equal(expected.Order(), ids.Order());
            Assert.Equal(expected[^1], ids[^1]);
        }
    }

    [Fact]
    public void Invalid_arguments_exit_before_opening_a_folder()
    {
        string[] words = ["local", "key", "parakeet", "--verbose", "gemini", "unknown", ""];
        int rejected = 0;
        for (int length = 1; length <= 3; length++)
        {
            foreach (int i in Enumerable.Range(0, (int)Math.Pow(words.Length, length)))
            {
                var args = new string[length];
                int number = i;
                for (int j = 0; j < length; j++)
                {
                    args[j] = words[number % words.Length];
                    number /= words.Length;
                }
                if ((length == 1 && args[0] is "local" or "parakeet" or "--verbose")
                    || (length == 2 && args[0] is "local" or "key"))
                {
                    continue;
                }
                using var run = new Scenario();
                Assert.Equal(2, run.Run(args));
                Assert.False(run.Created);
                Assert.Null(run.Saved);
                Assert.Contains("whisperjot-headless", run.Errors.ToString(), StringComparison.Ordinal);
                rejected++;
            }
        }
        Assert.Equal(382, rejected);
    }

    [Fact]
    public void Setup_uses_only_the_stub_and_never_opens_the_data_folder()
    {
        foreach (var name in new[] { "GeMiNi", "OPENAI", "unsupported" })
        {
            foreach (var text in new[] { "\r", "  \r", "fixture\r", "fixX\bture\r" })
            {
                using var run = new Scenario { Typed = text };
                bool known = name != "unsupported";
                bool saved = known && text.StartsWith("fix", StringComparison.Ordinal);
                int code = run.Run("key", name);
                Assert.Equal(!known ? 2 : saved ? 0 : 1, code);
                Assert.False(run.Created);
                Assert.Equal(known ? text.Length : 0, run.Index);
                SecretAccount? account = !saved ? null : name == "GeMiNi" ? SecretAccount.Gemini : SecretAccount.OpenAI;
                Assert.Equal(account, run.Saved);
                Assert.DoesNotContain("fixture", run.Output.ToString(), StringComparison.Ordinal);
                Assert.DoesNotContain("fixture", run.Errors.ToString(), StringComparison.Ordinal);
                Assert.Empty(Directory.GetFileSystemEntries(run.Layout.Root));
            }
        }
    }

    [Fact]
    public void Folder_ownership_precedes_settings_and_capture()
    {
        using var run = new Scenario();
        using (var held = DataFolderLock.TryAcquire(run.Layout))
        {
            Assert.NotNull(held);
            var prior = SynchronizationContext.Current;
            Assert.Equal(1, run.Run("local"));
            Assert.Contains(new DataFolderInUseException(run.Layout.Root).Message, run.Errors.ToString(), StringComparison.Ordinal);
            Assert.Same(prior, SynchronizationContext.Current);
            Assert.False(run.Created);
            Assert.False(run.Started);
            Assert.False(run.Capture.Started);
            Assert.Equal(run.Layout.LockFile, Assert.Single(Directory.GetFileSystemEntries(run.Layout.Root)));
        }
        Assert.Equal(0, run.Run("local"));
    }

    // SynchronizationContext.Send and BlockingCollection.CompleteAdding,
    // .NET 10 reference, checked 2026-12-26. Task completion is the barrier.
    [Fact]
    public async Task Owner_preserves_order_and_drains_accepted_work()
    {
        var token = TestContext.Current.CancellationToken;
        foreach (var order in new[] { "0123", "0213", "0231", "2013", "2031", "2301" })
        {
            for (int mask = 0; mask < 16; mask++)
            {
                using var owner = new SerialSynchronizationContext();
                var previous = SynchronizationContext.Current;
                var thread = Environment.CurrentManagedThreadId;
                var handled = new List<char>();
                owner.Run(async () =>
                {
                    Assert.Same(owner, SynchronizationContext.Current);
                    await Task.Run(() =>
                    {
                        foreach (char id in order)
                        {
                            void Handle(object? _)
                            {
                                Assert.Equal(thread, Environment.CurrentManagedThreadId);
                                Assert.Same(owner, SynchronizationContext.Current);
                                owner.Send(_ => handled.Add(id), null);
                            }
                            if ((mask & (1 << (id - '0'))) == 0)
                            {
                                owner.Post(Handle, null);
                            }
                            else
                            {
                                owner.Send(Handle, null);
                                Assert.Equal(id, handled[^1]);
                            }
                        }
                    }, token);
                    Assert.Equal(thread, Environment.CurrentManagedThreadId);
                    owner.Post(_ => handled.Add('!'), null);
                });
                Assert.Same(previous, SynchronizationContext.Current);
                owner.Post(_ => handled.Add('?'), null);
                Assert.Equal(order + "!", new string(handled.ToArray()));
            }
        }
        using var test = new SerialSynchronizationContext();
        test.Run(async () =>
        {
            await Task.Run(() =>
            {
                var error = Assert.Throws<InvalidOperationException>(() =>
                    test.Send(_ => throw new FormatException("fixture"), null));
                Assert.IsType<FormatException>(error.InnerException);
            }, token);
        });
    }
}
