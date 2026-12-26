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

using WhisperJot.Core.Audio;
using WhisperJot.Core.History;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Tests.History;
using WhisperJot.Core.Transcription;
using WhisperJot.Core.Transcription.Gguf;

namespace WhisperJot.Core.Tests.Transcription;

public sealed class ModelIdentityVerificationTests : RetryFixture
{
    private sealed class Runtime(Action change, bool partial) : ILocalSpeechRuntime
    {
        public async Task<ClipRun> TranscribeAsync(GgufModel model, float[] samples, IReadOnlyList<string> vocabulary,
            string? language, TimeSpan budget, CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            await Task.Yield();
            change();
            return new ClipRun(model.Id, partial);
        }
    }

    [Fact(Explicit = true)]
    public async Task Stored_model_identifies_the_run_even_when_selection_changes()
    {
        var token = TestContext.Current.CancellationToken;
        using var sandbox = new ModelSandbox();
        var alternate = sandbox.Model with { Id = "alternative", FileName = "another.gguf" };
        sandbox.Write(sandbox.Installed, sandbox.Bytes);
        sandbox.Write(GgufCatalog.FilePath(sandbox.Root, alternate), sandbox.Bytes);
        using var handler = new RecordingHandler();
        using var http = new HttpClient(handler);
        var policy = new FakePolicySource();
        var dictionary = new FakeDictionary();
        var cleanup = new GeminiCleanupPass(new GeminiClient(http, () => "fixture", Clock), dictionary, policy, Clock);
        var cases = from before in new[] { sandbox.Model, alternate }
                    from after in new GgufModel?[] { sandbox.Model, alternate, null }
                    from partial in new[] { true, false }
                    select (before, after, partial);
        var lost = new List<string>();
        foreach (var (before, after, partial) in cases)
        {
            GgufModel? current = before;
            var runtime = new Runtime(() => current = after, partial);
            var engine = new LocalModelEngine(() => current, _ => null, sandbox.Root, runtime, Clock);
            var service = new EngineTranscriptionService(engine, new RawPcmEncoder(), cleanup, policy, dictionary, () => false, Clock);
            using var queue = new RetryQueue(Store, service, Network, () => 0, () => TranscriptionProvider.Gguf, Clock);
            var folder = MakeRow(SessionStatus.Failed);
            var result = await queue.RetrySingleAsync(Record(folder), token);
            Assert.Equal(partial ? RetryOutcome.RecoveredPartly : RetryOutcome.Recovered, result);
            Store.Reindex();
            var saved = Meta(folder);
            var indexed = Assert.Single(Store.Records());
            Assert.Equal("gguf", saved.Provider);
            Assert.Equal(before.Id, saved.RawTranscript);
            Assert.Equal(before.Id, indexed.RawTranscript);
            Assert.Equal(partial, saved.IsPartial);
            if (saved.ModelId != before.Id)
            {
                lost.Add($"decoder={before.Id}, stored={saved.ModelId}, partial={partial}");
            }
            Assert.Equal(HistoryDeletion.Deleted, Store.Delete(indexed.Id, true));
        }
        Assert.Empty(handler.Requests);
        Assert.True(lost.Count == 0, $"{lost.Count} of 12 model mismatches. " + string.Join(" | ", lost.Take(4)));
    }
}
