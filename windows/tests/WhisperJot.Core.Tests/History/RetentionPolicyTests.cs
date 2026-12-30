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
using WhisperJot.Core.Storage;

namespace WhisperJot.Core.Tests.History;

public sealed class RetentionPolicyTests
{
    [Fact]
    public void A_sweep_rechecks_the_policy_before_removing_eligible_audio()
    {
        using var temp = new TempLayout();
        var time = new FakeTimeProvider();
        var folder = Path.Combine(temp.Layout.RecordingsRoot, "session");
        Directory.CreateDirectory(folder);
        SessionMetaFile.Write(new SessionMeta
        {
            Id = Guid.NewGuid(), StartedAt = time.GetUtcNow(), Status = SessionStatus.Inserted, RawTranscript = "saved",
        }, folder);
        var audio = FileLayout.AudioPcm(folder);
        File.WriteAllBytes(audio, [1]);
        File.WriteAllBytes(Path.Combine(folder, "audio.wav"), [1]);
        var policy = new RetentionPolicy(temp.Layout, time);
        var reads = 0;
        Assert.Equal(0, policy.PurgeExpiredAudio(() => reads++ == 0 ? RetentionPolicy.NeverKeep : RetentionPolicy.KeepForever));
        Assert.True(File.Exists(audio));
        // Change the setting between removal of the first file and the next.
        Assert.Equal(1, policy.PurgeExpiredAudio(() => Directory.GetFiles(folder, "audio.*").Length == 2
            ? RetentionPolicy.NeverKeep : RetentionPolicy.KeepForever));
        Assert.Single(Directory.GetFiles(folder, "audio.*"));
        Assert.Equal(1, policy.PurgeExpiredAudio(() => RetentionPolicy.NeverKeep));
    }
}
