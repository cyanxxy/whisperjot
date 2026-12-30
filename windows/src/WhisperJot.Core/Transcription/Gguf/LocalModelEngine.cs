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

using System.Buffers.Binary;
using WhisperJot.Core.Formatting;
using WhisperJot.Core.Storage;

namespace WhisperJot.Core.Transcription.Gguf;

/// <summary>
/// The native speech runtime: a loaded GGUF model that turns samples into
/// words. Implemented on Windows over transcribe.cpp; a fake in tests.
/// </summary>
public interface ILocalSpeechRuntime
{
    /// <summary>
    /// Transcribes 16 kHz mono samples with <paramref name="model"/>, loading
    /// it first if another (or none) is loaded. Calls are serialized.
    /// </summary>
    /// <param name="model">An installed model.</param>
    /// <param name="samples">16 kHz mono, in [-1, 1].</param>
    /// <param name="vocabulary">Dictionary terms, in priority order; a model that cannot use them ignores them.</param>
    /// <param name="language">The language to tell the model, or null to let it hear for itself.</param>
    /// <param name="budget">How long the caller will wait: a recovery that would outlast it is not started.</param>
    /// <param name="cancellationToken">Cancels the wait for the runtime and the pieces not yet run, not a run already started.</param>
    /// <returns>The transcript, possibly empty, and whether the model reached the end of the audio.</returns>
    /// <exception cref="TranscriptionException">With <see cref="TranscriptionErrorKind.LocalModel"/>: the load or the run failed.</exception>
    Task<ClipRun> TranscribeAsync(
        GgufModel model, float[] samples, IReadOnlyList<string> vocabulary, string? language, TimeSpan budget,
        CancellationToken cancellationToken);
}

/// <summary>
/// A GGUF model on this PC behind the engine seam, so the Dictionary, the tone
/// pass, History and the retry queue apply to it unchanged.
/// </summary>
public sealed class LocalModelEngine : ITranscriptionEngine
{
    /// <summary>
    /// Parakeet's shortest input: shorter clips are padded with silence to this
    /// length. From Hex (<c>dictation.rs</c>, <c>MINIMUM_PARAKEET_DURATION</c>),
    /// which pads every Parakeet clip so a one-word dictation still decodes. The
    /// other families are given the same: Whisper pads to 30 s itself.
    /// </summary>
    internal static readonly TimeSpan MinimumInput = TimeSpan.FromMilliseconds(1500);

    /// <summary>Time for loading the model on top of the run itself.</summary>
    internal static readonly TimeSpan LoadAllowance = TimeSpan.FromMinutes(1);

    /// <summary>What History records when the chosen model is gone.</summary>
    internal const string NoModel = "none";

    private readonly Func<GgufModel?> _model;
    private readonly Func<GgufModel, string?> _language;
    private readonly FileLayoutRoot _root;
    private readonly ILocalSpeechRuntime _runtime;
    private readonly TimeProvider _time;

    /// <summary>Creates the engine.</summary>
    /// <param name="model">The model chosen now, read per dictation; null when the chosen one is gone.</param>
    /// <param name="language">The language to tell a model, or null.</param>
    /// <param name="root">The app's data folder, where models are installed.</param>
    /// <param name="runtime">The native runtime.</param>
    /// <param name="time">The clock for the deadline.</param>
    public LocalModelEngine(
        Func<GgufModel?> model, Func<GgufModel, string?> language, FileLayoutRoot root, ILocalSpeechRuntime runtime, TimeProvider? time = null)
    {
        _model = model;
        _language = language;
        _root = root;
        _runtime = runtime;
        _time = time ?? TimeProvider.System;
    }

    /// <inheritdoc />
    public string ModelId => _model()?.Id ?? NoModel;

    /// <inheritdoc />
    public ITranscriptionEngine ForRequest(TranscriptionSelection? selection)
    {
        var model = selection is null ? _model() : selection.LocalModel;
        var language = selection is null && model is not null ? _language(model) : selection?.LocalLanguage;
        return new LocalModelEngine(() => model, _ => language, _root, _runtime, _time);
    }

    /// <inheritdoc />
    public bool AnswersTheSameTwice => true;

    /// <inheritdoc />
    public async Task<string> TranscribeAsync(
        AudioUpload upload, IReadOnlyList<string> keywords, TimeSpan deadline, CancellationToken cancellationToken) =>
        (await TranscriptAsync(upload, keywords, deadline, cancellationToken).ConfigureAwait(false)).Text;

    /// <inheritdoc />
    public async Task<EngineTranscript> TranscriptAsync(
        AudioUpload upload, IReadOnlyList<string> keywords, TimeSpan deadline, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(upload);
        // Once: the choice can change while this runs.
        if (_model() is not { } model)
        {
            throw new TranscriptionException(
                TranscriptionErrorKind.ModelUnavailable, "The model you chose is no longer on this PC. Pick another in Settings › Transcription", NoModel);
        }
        if (!GgufCatalog.IsInstalled(_root, model))
        {
            // ModelUnavailable, not LocalModel: the recording waits in History
            // for the download, which drains it, instead of being retried
            // against a model that is not there.
            throw new TranscriptionException(
                TranscriptionErrorKind.ModelUnavailable,
                $"Download {model.DisplayName} in Settings › Transcription", model.Id);
        }
        if (upload.MimeType != RawPcmEncoder.MimeType)
        {
            throw new ArgumentException($"{nameof(LocalModelEngine)} takes {RawPcmEncoder.MimeType}, not {upload.MimeType}.", nameof(upload));
        }

        var samples = Samples(upload.Data.Span);
        if (samples.Length == 0)
        {
            throw new TranscriptionException(TranscriptionErrorKind.EmptyTranscript);
        }
        // The shared deadline assumes a service several times faster than real
        // time; a CPU running a long dictation may not be. What a deadline is
        // for here is a run that hangs, and one slower than the audio itself is
        // no use anyway, so the budget is real time plus the load.
        var duration = TimeSpan.FromSeconds((double)samples.Length / FileLayout.SampleRate);
        var budget = TimeSpan.FromTicks(Math.Max(deadline.Ticks, (duration + LoadAllowance).Ticks));
        // Cancelled however this ends: once nobody waits, the pieces not yet run
        // would only hold up the next dictation.
        using var abandoned = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        try
        {
            var heard = await _runtime.TranscribeAsync(model, samples, keywords, _language(model), budget, abandoned.Token)
                .WaitAsync(budget, _time, cancellationToken)
                .ConfigureAwait(false);
            return new EngineTranscript(LocalTranscriptHygiene.Apply(heard.Text), heard.StoppedEarly);
        }
        catch (TimeoutException e)
        {
            // A run cannot be stopped once it starts; the runtime finishes it
            // and the next dictation waits its turn. LocalModel rather than
            // Timeout, which would park the recording to wait for a network.
            throw new TranscriptionException(TranscriptionErrorKind.LocalModel, "no answer within the deadline", innerException: e);
        }
        finally
        {
            await abandoned.CancelAsync().ConfigureAwait(false);
        }
    }

    /// <summary>
    /// The 16 kHz mono s16le master as the floats the runtime takes, padded
    /// with silence to <see cref="MinimumInput"/>. A trailing odd byte (a
    /// process killed mid-sample) is dropped; no audio at all stays empty.
    /// </summary>
    internal static float[] Samples(ReadOnlySpan<byte> pcm)
    {
        var samples = Unpadded(pcm);
        var minimum = (int)(MinimumInput.TotalSeconds * FileLayout.SampleRate);
        if (samples.Length > 0 && samples.Length < minimum)
        {
            Array.Resize(ref samples, minimum);
        }
        return samples;
    }

    /// <summary>The master as floats, as long as it is.</summary>
    internal static float[] Unpadded(ReadOnlySpan<byte> pcm)
    {
        var samples = new float[pcm.Length / 2];
        for (var i = 0; i < samples.Length; i++)
        {
            samples[i] = BinaryPrimitives.ReadInt16LittleEndian(pcm[(2 * i)..]) / 32768f;
        }
        return samples;
    }
}
