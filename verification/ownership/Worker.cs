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
using WhisperJot.Core.Network;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Transcription;

// This process knows only a temporary root supplied by the verification
// driver. No platform assembly, keyboard hook or HTTP implementation.
internal sealed class Worker
{
    private sealed class Online : INetworkReachability
    {
        public NetworkStatus Status => NetworkStatus.Online;
        public event EventHandler<NetworkStatusChangedEventArgs>? StatusChanged { add { } remove { } }
    }

    private sealed class Endpoint : ITranscriptionService
    {
        internal readonly TaskCompletionSource Started = new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal readonly TaskCompletionSource<TranscriptionResult> Answer = new(TaskCreationOptions.RunContinuationsAsynchronously);

        public Task<TranscriptionResult> TranscribeAsync(string path, TimeSpan duration, DictationContext context, CancellationToken token)
        {
            Started.SetResult();
            return Answer.Task;
        }
    }

    internal static async Task Main(string[] args)
    {
        if (args is ["activation"])
        {
            Environment.ExitCode = Activation.Check() ? 0 : 1;
            await Setup.CheckAsync();
            Shutdown.Check();
            return;
        }
        var layout = new FileLayout(args.Single());
        var endpoint = new Endpoint();
        DataFolderLock? held = null;
        HistoryStore? store = null;
        RetryQueue? queue = null;
        Task? pending = null;
        Console.WriteLine("ready");
        while (Console.ReadLine() is { } line)
        {
            string[] command = line.Split(' ');
            if (command[0] == "try")
            {
                if (held is not null) { throw new InvalidOperationException("already acquired"); }
                held = DataFolderLock.TryAcquire(layout);
                Console.WriteLine(held is null ? "busy" : "owner");
            }
            else if (command[0] == "leave")
            {
                queue?.Dispose();
                queue = null;
                held!.Dispose();
                held = null;
                Console.WriteLine("released");
            }
            else if (command[0] == "exit")
            {
                // Return without disposing the handle to test process cleanup.
                return;
            }
            else if (command[0] == "begin")
            {
                if (held is null) { throw new InvalidOperationException("no folder"); }
                store = new HistoryStore(layout);
                string mode = command[1];
                bool first = command[2] == "first";
                if (first)
                {
                    var meta = new SessionMeta
                    {
                        Id = Guid.NewGuid(), StartedAt = DateTimeOffset.UnixEpoch, AudioDurationSeconds = 1,
                        Status = mode switch
                        {
                            "manual" => SessionStatus.Failed,
                            "drain" => SessionStatus.QueuedForRetry,
                            "recovery" => SessionStatus.Recorded,
                            _ => throw new InvalidOperationException(mode),
                        },
                    };
                    string folder = layout.MakeSessionFolder(meta.Id, meta.StartedAt);
                    await File.WriteAllBytesAsync(FileLayout.AudioPcm(folder), new byte[32000]);
                    if (!store.Persist(meta, folder)) { throw new IOException("seed failed"); }
                }
                int days = first ? RetentionPolicy.NeverKeep : RetentionPolicy.KeepForever;
                queue = new RetryQueue(store, endpoint, new Online(), () => days, () => TranscriptionProvider.Gemini);
                var session = Directory.GetDirectories(layout.RecordingsRoot).Single();
                var record = DictationRecord.From(SessionMetaFile.TryRead(session)!, session);
                pending = mode switch
                {
                    "manual" => queue.RetrySingleAsync(record),
                    "drain" => queue.StartAsync(),
                    "recovery" => new RecoveryScanner(store, endpoint, () => days, () => TranscriptionProvider.Gemini)
                        .ScanAndRecoverAsync(),
                    _ => throw new InvalidOperationException(mode),
                };
                if (await Task.WhenAny(endpoint.Started.Task, pending) != endpoint.Started.Task)
                {
                    await pending;
                    throw new InvalidOperationException("transcription did not start");
                }
                Console.WriteLine("pending");
            }
            else if (command[0] == "finish")
            {
                string word = command[1];
                if (word == "timeout")
                {
                    endpoint.Answer.SetException(new TranscriptionException(TranscriptionErrorKind.Timeout));
                }
                else
                {
                    endpoint.Answer.SetResult(new TranscriptionResult(word, word, "fixture", IsPartial: word == "partial"));
                }
                try
                {
                    await pending!;
                    Console.WriteLine("done");
                }
                catch (ObjectDisposedException error)
                {
                    // Report disposal separately from the contents on disk.
                    Console.WriteLine("disposed " + error.ObjectName);
                }
            }
            else if (command[0] == "state")
            {
                if (held is null) { throw new InvalidOperationException("no folder"); }
                var folder = Directory.GetDirectories(layout.RecordingsRoot).Single();
                var meta = SessionMetaFile.TryRead(folder)!;
                var indexed = store!.Find(DictationRecord.RecordId(meta.Id));
                var audio = File.Exists(FileLayout.AudioPcm(folder));
                Console.WriteLine($"{meta.Status}/{meta.CleanedTranscript}/{indexed?.DisplayText}/{audio}");
            }
            else
            {
                throw new InvalidOperationException(line);
            }
        }
        queue?.Dispose();
        held?.Dispose();
    }
}
