// Copyright 2026 Google LLC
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
using WhisperJot.Core.Storage;
using WhisperJot.Core.Tests.Session;

namespace WhisperJot.Core.Tests.History;

public sealed class HistoryReconciliationTests : RetryFixture
{
    [Fact]
    public async Task Clock_rollback_does_not_hide_an_interruption()
    {
        MakeRow(SessionStatus.Recorded, ageSeconds: -1);
        await new RecoveryScanner(Store, Stub, () => 0, () => Chosen)
            .ScanAndRecoverAsync(TestContext.Current.CancellationToken);
        Assert.Single(Store.Records());
        Assert.Empty(Store.InterruptedRecords());
    }

    [Fact]
    public async Task A_cancel_before_stop_stays_manual_only_on_restart()
    {
        using var h = new CoordinatorHarness();
        h.Capture.Result = new(192000, TimeSpan.FromSeconds(12), []);
        h.Capture.StopDelay = TimeSpan.FromSeconds(1);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        var folder = h.Coordinator.ActiveSessionFolder!;
        await File.WriteAllBytesAsync(FileLayout.AudioPcm(folder), new byte[384000], TestContext.Current.CancellationToken);
        SessionStatus? atCancel = null;
        h.Coordinator.Changed += (_, _) =>
        {
            if (h.State is WhisperJot.Core.Session.DictationState.Cancelled)
            {
                atCancel ??= Meta(folder).Status;
            }
        };
        h.Handle(HotkeyIntent.Cancel);
        Assert.Equal(SessionStatus.Cancelled, atCancel);
        Assert.IsType<WhisperJot.Core.Session.DictationState.Cancelled>(h.State);
        var copy = Directory.CreateDirectory(Path.Combine(Layout.RecordingsRoot, Path.GetFileName(folder))).FullName;
        foreach (var file in Directory.GetFiles(folder))
        {
            File.Copy(file, Path.Combine(copy, Path.GetFileName(file)));
        }
        Store.Reindex();
        Assert.Empty(Store.Records());
        SessionMetaFile.Write(Meta(copy) with { RunId = Guid.NewGuid() }, copy);
        h.RunToCompletion(h.Coordinator.PrepareForTerminationAsync);
        await new RecoveryScanner(Store, Stub, () => 0, () => Chosen)
            .ScanAndRecoverAsync(TestContext.Current.CancellationToken);
        Assert.Equal(0, Stub.CallCount);
        Assert.Equal(SessionStatus.Cancelled, Assert.Single(Store.Records()).Status);
        Assert.Empty(Store.RetryableRecords());
    }
}
