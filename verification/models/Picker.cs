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

using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription.Gguf;
using WhisperJot.Platform.Windows;

namespace Microsoft.UI.Xaml
{
    public enum Visibility { Visible, Collapsed }
}

namespace WhisperJot.Core.Transcription.Gguf
{
    // Fail during the temporary manifest write at three persisted prefixes.
    internal static class ManifestWrite
    {
        internal static int Cut;
        internal static void Interrupt(Stream stream, ReadOnlySpan<byte> bytes)
        {
            int length = Cut switch { 0 => 0, 1 => bytes.Length / 2, _ => bytes.Length - 1 };
            stream.Write(bytes[..length]);
            throw new IOException("fixture interrupted during manifest write");
        }
    }
}

namespace WhisperJot.App.Pages
{
    internal sealed class Services(FileLayoutRoot root, SynchronizationContext owner)
    {
        private IReadOnlyList<GgufModel>? _imported;
        public ImportedModels Imports { get; } = new(root);
        public ModelDownloads ModelDownloads { get; } = new(owner);
        public int Changes { get; private set; }
        private void OnLocalModelArrived(GgufModel model) => Changes++;
        /* service */
    }

    internal sealed record PickedFile(string Path)
    {
        public string Name => System.IO.Path.GetFileName(Path);
    }

    internal sealed class Picker(string? path)
    {
        internal Task<PickedFile?> PickSingleFileAsync() => Task.FromResult(path is null ? null : new PickedFile(path));
    }

    internal sealed class Page(Services services, CancellationTokenSource closing)
    {
        private readonly Services _services = services;
        private readonly CancellationTokenSource _closing = closing;
        private readonly Dictionary<string, LocalModelRow> _modelRows = new(StringComparer.Ordinal);
        internal sealed class Button { internal bool IsEnabled { get; set; } = true; }
        internal sealed class Card { internal string Description { get; set; } = ""; }
        internal Button ImportButton { get; } = new();
        internal Card ImportCard { get; } = new();
        internal LocalModelRow Current() => RowOf(_services.Imported.Single());
        /* rows */
        internal async Task ImportAsync(Picker picker)
        {
            /* action */
        }
    }

    internal static class Check
    {
        private static void Require(bool ok, string step)
        {
            if (!ok) { throw new InvalidOperationException(step); }
        }

        public static int Main(string[] args)
        {
            using var owner = new SerialSynchronizationContext();
            int failures = 0;
            owner.Run(async () =>
            {
                var root = new FileLayoutRoot(args[1]);
                Directory.CreateDirectory(root.Root);
                var services = new Services(root, owner);
                using var closing = new CancellationTokenSource();
                var page = new Page(services, closing);
                string original = Path.Combine(args[0], "whisper-3-0.gguf");
                string alpha = Path.Combine(root.Root, "Alpha.gguf");
                string beta = Path.Combine(root.Root, "Beta.gguf");
                File.Copy(original, alpha);
                File.Copy(original, beta);
                await page.ImportAsync(new Picker(null));
                Require(page.ImportButton.IsEnabled && services.Imported.Count == 0, "picker cancelled");
                await page.ImportAsync(new Picker(alpha));
                var row = page.Current();
                Require(row.Name == "Alpha" && page.ImportButton.IsEnabled, "initial import");
                await page.ImportAsync(new Picker(beta));
                var refreshed = page.Current();
                var stored = new ImportedModels(root).List().Single();
                Require(row.Id == stored.Id && services.Changes == 2, "model identity");
                var selected = LocalModels.Choose(new SettingsSnapshot(), row.Model);
                Require(LocalModels.Chosen(selected.TranscriptionProvider, selected, services.Imported, "en")?.Id == row.Id, "chosen");
                var reopened = new Page(services, closing).Current();
                Require(reopened.Name == stored.DisplayName, "reopened window");
                if (refreshed.Name != stored.DisplayName || refreshed.RemoveName != reopened.RemoveName)
                {
                    failures++;
                    Console.WriteLine($"FAIL import picker name: {page.ImportCard.Description} row={refreshed.Name} reopened={reopened.Name}");
                }
                int lost = 0;
                for (int cut = 0; cut < 3; cut++)
                {
                    ManifestWrite.Cut = cut;
                    try
                    {
                        await new InterruptedImport(root).ImportAsync(alpha, null, closing.Token);
                        throw new InvalidOperationException("missing interruption");
                    }
                    catch (GgufInstallException error) when (error.InnerException is IOException)
                    {
                        if (new ImportedModels(root).List().SingleOrDefault()?.DisplayName != stored.DisplayName) { lost++; }
                        Require(Directory.GetFiles(GgufCatalog.Directory(root)).Length == 2, "staging cleanup");
                    }
                    Require(File.Exists(GgufCatalog.FilePath(root, stored)), "original model copy");
                    var repaired = await services.ImportAsync(beta, null, closing.Token);
                    Require(repaired.Id == stored.Id && services.Imported.Count == 1, "repair");
                }
                if (lost != 0)
                {
                    failures++;
                    Console.WriteLine($"FAIL interrupted duplicate import: {lost} of 3 hidden after restart");
                }
                var orders = await File.ReadAllLinesAsync(Path.Combine(args[0], "orders.txt"));
                Require(orders.Length == 10, "interleaving coverage");
                int unsafeOrders = 0;
                var leftovers = new List<string>();
                foreach (var line in orders)
                {
                    var fields = line.Split(' ');
                    var local = new FileLayoutRoot(Path.Combine(root.Root, fields[0]));
                    var import = new ImportedModels(local);
                    var prior = await import.ImportAsync(alpha, null, closing.Token);
                    string file = GgufCatalog.FilePath(local, prior);
                    string State() => (File.Exists(file) ? "1" : "0") + (File.Exists(Path.ChangeExtension(file, ".json")) ? "1" : "0");
                    var control = new UnguardedImport(local) { Order = fields[0] };
                    await control.ImportAsync(beta, null, closing.Token);
                    await control.Removal;
                    Require(fields[1] == State(), $"control {line} observed {State()}");
                    if (State()[0] != State()[1]) { unsafeOrders++; }

                    await import.ImportAsync(alpha, null, closing.Token);
                    var competing = new InterleavedImport(local) { Order = fields[0] };
                    var result = await competing.ImportAsync(beta, null, closing.Token);
                    Require(prior.Id == result.Id, "duplicate ID");
                    await competing.Removal;
                    string state = State();
                    Require((fields[0][0] == 'X' ? "11" : "00") == state, $"order {line} observed {state}");
                    Require(import.List().Count == (state == "11" ? 1 : 0), "reopened list");
                    if (state[0] != state[1]) { leftovers.Add(line); }
                }
                Require(unsafeOrders == 4, "missing interleaving controls");
                if (leftovers.Count != 0)
                {
                    failures++;
                    Console.WriteLine($"FAIL import/remove order: {string.Join(" | ", leftovers)}");
                }
                Require(File.Exists(alpha) && File.Exists(beta), "both sources");
            });
            return failures == 0 ? 0 : 1;
        }
    }
}
