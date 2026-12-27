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
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Tests.History;

namespace WhisperJot.Core.Tests.Session;

public sealed class CoordinatorVerificationTests : RetryFixture
{
    [Fact]
    public Task Restart_after_cancel() => CheckRestartAsync(false, TestContext.Current.CancellationToken);

    [Fact(Explicit = true)]
    public Task Restart_after_refused_cancel_marker() => CheckRestartAsync(true, TestContext.Current.CancellationToken);

    [Fact]
    public async Task Quit_then_recover_two_sessions()
    {
        var token = TestContext.Current.CancellationToken;
        var bits = new[] { false, true };
        var cases = from first in bits from second in bits from switched in bits select (first, second, switched);
        foreach (var (releaseFirst, releaseSecond, switched) in cases)
        {
            using var h = new CoordinatorHarness(currentProvider: () => TranscriptionProvider.Gemini);
            var a = h.Capture;
            a.Result = new(192_000, TimeSpan.FromSeconds(12), []);
            a.StopDelay = TimeSpan.FromMilliseconds(200);
            Assert.True(h.Handle(HotkeyIntent.Begin));
            h.Pump();
            var old = h.Coordinator.ActiveSessionFolder!;
            await File.WriteAllBytesAsync(FileLayout.AudioPcm(old), new byte[384_000], token);
            if (releaseFirst)
            {
                h.Handle(HotkeyIntent.Finalize);
            }
            h.Handle(HotkeyIntent.Cancel);
            h.Capture = new FakeCapture(h.Time) { StopDelay = TimeSpan.FromMilliseconds(100) };
            Assert.True(h.Handle(HotkeyIntent.Begin));
            h.Pump();
            var current = h.Coordinator.ActiveSessionFolder!;
            await File.WriteAllBytesAsync(FileLayout.AudioPcm(current), new byte[32_000], token);
            if (releaseSecond)
            {
                h.Handle(HotkeyIntent.Finalize);
            }
            h.RunToCompletion(h.Coordinator.PrepareForTerminationAsync);
            Assert.Equal(1, a.StopCount);
            Assert.Equal(1, h.Capture.StopCount);
            Assert.Null(h.Inserter.InsertedText);
            Assert.Equal(0, h.Transcription.Calls);
            Assert.Equal(SessionStatus.Cancelled, Meta(old).Status);
            Assert.Equal(SessionStatus.Recorded, Meta(current).Status);
            var run = Guid.NewGuid();
            foreach (var folder in new[] { old, current })
            {
                var copy = Directory.CreateDirectory(Path.Combine(Layout.RecordingsRoot, Path.GetFileName(folder))).FullName;
                File.Copy(FileLayout.AudioPcm(folder), FileLayout.AudioPcm(copy));
                File.Copy(Path.Combine(folder, "auto-recover"), Path.Combine(copy, "auto-recover"));
                SessionMetaFile.Write(Meta(folder) with { RunId = run }, copy);
            }
            Chosen = switched ? TranscriptionProvider.OpenAI : TranscriptionProvider.Gemini;
            var scanner = new RecoveryScanner(Store, Stub, () => 0, () => Chosen);
            var before = Stub.CallCount;
            await scanner.ScanAndRecoverAsync(token);
            await scanner.ScanAndRecoverAsync(token);
            Assert.Equal(switched ? 0 : 1, Stub.CallCount - before);
            Assert.Equal(SessionStatus.Cancelled, Store.Find(Record(old).Id)?.Status);
            Assert.Equal(switched ? SessionStatus.QueuedForRetry : SessionStatus.Recovered, Store.Find(Record(current).Id)?.Status);
            Assert.Empty(Store.RetryableRecords());
            Assert.Equal(2, Store.Records().Count);
            Assert.Equal(0, Store.DeleteAll(removeFolders: true));
        }
    }

    // Refuse the temp file, leaving the previous metadata readable. Directory.CreateDirectory
    // (.NET 10 reference, checked 2026-12-26) is idempotent when both writes fail.
    private async Task CheckRestartAsync(bool refuseMarker, CancellationToken token)
    {
        var violations = new List<string>();
        foreach (var released in new[] { false, true })
        {
            foreach (var refuseFinal in new[] { false, true })
            {
                using var h = new CoordinatorHarness(currentProvider: () => TranscriptionProvider.Gemini);
                h.Capture.Result = new(192_000, TimeSpan.FromSeconds(12), []);
                h.Capture.StopDelay = TimeSpan.FromSeconds(1);
                Assert.True(h.Handle(HotkeyIntent.Begin));
                h.Pump();
                Assert.True(h.Capture.Started);
                var folder = h.Coordinator.ActiveSessionFolder!;
                var pcm = new byte[384_000];
                Array.Fill(pcm, (byte)1);
                await File.WriteAllBytesAsync(FileLayout.AudioPcm(folder), pcm, token);
                if (released)
                {
                    h.Handle(HotkeyIntent.Finalize);
                }
                var temp = FileLayout.MetaJson(folder) + ".tmp";
                if (refuseMarker)
                {
                    Directory.CreateDirectory(temp);
                }
                h.Handle(HotkeyIntent.Cancel);
                Assert.IsType<DictationState.Cancelled>(h.State);
                var pending = Meta(folder);
                if (refuseFinal)
                {
                    Directory.CreateDirectory(temp);
                }
                else if (Directory.Exists(temp))
                {
                    Directory.Delete(temp);
                }
                h.RunToCompletion(h.Coordinator.PrepareForTerminationAsync);
                var finished = Meta(folder);
                foreach (var (cut, snapshot) in new[] { ("before stop", pending), ("after stop", finished) })
                {
                    var copy = Directory.CreateDirectory(Path.Combine(Layout.RecordingsRoot, Path.GetFileName(folder))).FullName;
                    File.Copy(FileLayout.AudioPcm(folder), FileLayout.AudioPcm(copy));
                    File.Copy(Path.Combine(folder, "auto-recover"), Path.Combine(copy, "auto-recover"));
                    SessionMetaFile.Write(snapshot with { RunId = Guid.NewGuid() }, copy);
                    var before = Stub.CallCount;
                    await new RecoveryScanner(Store, Stub, () => 0, () => Chosen).ScanAndRecoverAsync(token);
                    if (Stub.CallCount != before || Assert.Single(Store.Records()).Status != SessionStatus.Cancelled
                        || Store.RetryableRecords().Count != 0)
                    {
                        violations.Add($"{cut}, released={released}, refused marker={refuseMarker}, refused final={refuseFinal}, " +
                            $"saved={snapshot.Status}, requests={Stub.CallCount - before}");
                    }
                    Assert.Equal(HistoryDeletion.Deleted, Store.Delete(Record(copy).Id, removeFolder: true));
                }
            }
        }
        Assert.True(violations.Count == 0, string.Join(Environment.NewLine, violations));
    }

    private enum Arrival { Warming, Recording, Finalizing, Transcribing, Done }

    private enum Edit { Leave, Correct, Delete, CorrectThenDelete }

    [Fact]
    public void Cancelled_capture_cannot_replace_the_next_dictation()
    {
        var outcomes = new[]
        {
            (InsertionOutcome.Inserted, DictationOutcome.Inserted, SessionStatus.Inserted),
            (InsertionOutcome.FellBackToClipboard, DictationOutcome.CopiedToClipboard, SessionStatus.CopiedToClipboard),
            (InsertionOutcome.FrontmostChanged, DictationOutcome.AwaitingChip, SessionStatus.AwaitingChip),
            (InsertionOutcome.BlockedSecureField, DictationOutcome.HeldForSecureField, SessionStatus.HeldSecure),
        };
        var schedules = from arrival in Enum.GetValues<Arrival>()
                        from released in new[] { false, true }
                        from seconds in new[] { 9, 10 }
                        from partial in new[] { false, true }
                        from edit in Enum.GetValues<Edit>()
                        from outcome in outcomes
                        select (arrival, released, seconds, partial, edit, outcome);
        foreach (var (arrival, released, seconds, partial, edit, outcome) in schedules)
        {
            Handoff(arrival, released, seconds, partial, edit, outcome);
        }
    }

    private void Handoff(Arrival arrival, bool released, int seconds, bool partial, Edit edit,
        (InsertionOutcome Insertion, DictationOutcome Outcome, SessionStatus Status) result)
    {
        var trace = $"{arrival}, release={released}, duration={seconds}, partial={partial}, {edit}, {result.Insertion}";
        using var h = new CoordinatorHarness();
        h.Coordinator.SessionUpdated += (_, e) => Store.IndexIfPresent(e.Meta, e.Folder);
        h.Coordinator.SessionDiscarded += (_, e) => Store.Delete(DictationRecord.RecordId(e.SessionId), false);
        var first = h.Capture;
        first.StopDelay = TimeSpan.FromMilliseconds(100);
        first.Result = new(16_000 * seconds, TimeSpan.FromSeconds(seconds), []);
        Assert.True(h.Handle(HotkeyIntent.Begin), trace);
        h.Pump();
        var old = h.Coordinator.ActiveSessionFolder!;
        if (released)
        {
            h.Handle(HotkeyIntent.Finalize);
        }
        h.Handle(HotkeyIntent.Cancel);
        var delay = TimeSpan.FromMilliseconds(200);
        h.Capture = new FakeCapture(h.Time)
        {
            StartDelay = arrival == Arrival.Warming ? delay : TimeSpan.Zero,
            StopDelay = arrival == Arrival.Finalizing ? delay : TimeSpan.Zero,
        };
        h.Transcription.Delay = arrival == Arrival.Transcribing ? delay : TimeSpan.Zero;
        h.Transcription.Result = new("raw", "clean", "stub", partial);
        Assert.True(h.Handle(HotkeyIntent.Begin), trace);
        h.Pump();
        var folder = h.Coordinator.ActiveSessionFolder!;
        Assert.NotEqual(old, folder);
        var id = Record(folder).Id;
        var correct = edit is Edit.Correct or Edit.CorrectThenDelete;
        var delete = edit is Edit.Delete or Edit.CorrectThenDelete;
        var insertions = 0;
        var edited = false;
        h.Inserter.Outcome = result.Insertion;
        h.Inserter.During = () =>
        {
            insertions++;
            // The coordinator catches inserter exceptions. Assert the observed
            // effects outside the callback so a failed assertion cannot be swallowed.
            if (Store.Find(id) is not { DisplayText: "clean" } row || Meta(folder).CleanedTranscript != "clean")
            {
                return;
            }
            edited = (!correct || Store.UpdateTranscript(row, "fix"))
                && (!delete || Store.Delete(id, true) == HistoryDeletion.Deleted);
        };
        if (arrival is not (Arrival.Warming or Arrival.Recording))
        {
            h.Handle(HotkeyIntent.Finalize);
        }
        h.Elapse(TimeSpan.FromMilliseconds(120));
        Assert.True(arrival switch
        {
            Arrival.Warming => h.State is DictationState.Warming,
            Arrival.Recording => h.State is DictationState.Recording,
            Arrival.Finalizing => h.State is DictationState.Finalizing,
            Arrival.Transcribing => h.State is DictationState.Transcribing,
            Arrival.Done => h.State is DictationState.Done,
            _ => false,
        }, $"{trace}, reached {h.State}");
        Assert.Equal(seconds < 10 ? null : SessionStatus.Cancelled, SessionMetaFile.TryRead(old)?.Status);
        if (arrival is Arrival.Warming or Arrival.Recording)
        {
            h.WaitUntil(() => h.State is DictationState.Recording);
            h.Handle(HotkeyIntent.Finalize);
        }
        h.Settle();
        Assert.True(edited, trace);
        Assert.Equal(1, h.Transcription.Calls);
        Assert.Equal(1, insertions);
        Assert.Equal(new DictationState.Done(result.Outcome), h.State);
        Assert.Equal(1, first.StopCount);
        Assert.Equal(1, h.Capture.StopCount);
        var expected = delete ? null : correct ? "fix" : "clean";
        Assert.Equal(expected, h.Coordinator.LastResult);
        Assert.Equal(expected, Store.Find(id)?.DisplayText);
        var saved = SessionMetaFile.TryRead(folder);
        Assert.Equal(expected, saved?.CleanedTranscript);
        Assert.Equal(delete ? null : result.Status, saved?.Status);
        Assert.Equal(delete ? null : "raw", saved?.RawTranscript);
        Assert.Equal(delete ? null : partial, saved?.IsPartial);
        Assert.Equal((seconds < 10 ? 0 : 1) + (delete ? 0 : 1), Store.Records().Count);
        Store.DeleteAll(removeFolders: false);
    }
}
