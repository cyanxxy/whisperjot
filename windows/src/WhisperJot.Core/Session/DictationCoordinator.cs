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

using System.Diagnostics;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using WhisperJot.Core.Audio;
using WhisperJot.Core.History;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Transcription;
using static WhisperJot.Core.Session.DictationEvent;
using static WhisperJot.Core.Session.DictationState;

namespace WhisperJot.Core.Session;

/// <summary>Everything the coordinator needs from the outside world.</summary>
/// <param name="AudioFactory">A fresh capture engine per session.</param>
/// <param name="Transcription">Turns the recording into text.</param>
/// <param name="Insertion">Puts the text at the cursor.</param>
/// <param name="Layout">Where session folders live.</param>
public sealed record DictationCoordinatorDependencies(
    Func<IAudioCapture> AudioFactory,
    ITranscriptionService Transcription,
    ITextInserter Insertion,
    FileLayout Layout)
{
    /// <summary>The foreground app at key-down.</summary>
    public Func<DictationContext> ContextProvider { get; init; } = () => DictationContext.Empty;

    /// <summary>The clock for timestamps, timers and delays.</summary>
    public TimeProvider Time { get; init; } = TimeProvider.System;

    /// <summary>Whether speech is judged against the room, read once at key-down.</summary>
    public Func<bool> NoiseHandlingEnabled { get; init; } = () => false;

    /// <summary>The service chosen now, recorded with each dictation at key-down.</summary>
    public Func<TranscriptionProvider>? CurrentProvider { get; init; }

    /// <summary>Capture the complete request before the microphone opens.</summary>
    public Func<TranscriptionSelection>? CurrentSelection { get; init; }

    /// <summary>
    /// Why a session must not start right now (a password field has focus),
    /// shown as the coaching hint; null when it may. Injected because the real
    /// check reads system state that tests must never depend on.
    /// </summary>
    public Func<string?> BeginRefusal { get; init; } = () => null;

    /// <summary>
    /// Vocabulary hints from the target window, gathered while the user
    /// speaks. Never awaited: hints that are not ready when the recording ends
    /// are skipped rather than allowed to delay the words.
    /// </summary>
    public Func<DictationContext, CancellationToken, Task<IReadOnlyList<string>>>? ScreenTerms { get; init; }

    /// <summary>
    /// Whether keyboard focus is in a password field (F18). Asked at key-down,
    /// in parallel with the engine start because the answer comes from another
    /// process and can take a while; a yes cancels the session and deletes its
    /// audio, so a password is never recorded, uploaded or stored.
    /// </summary>
    public Func<DictationContext, CancellationToken, Task<bool>>? SecureFieldProbe { get; init; }

    /// <summary>The hint shown when <see cref="SecureFieldProbe"/> stops a session.</summary>
    public string SecureFieldHint { get; init; } = "Can't dictate into a password field";

    /// <summary>Diagnostics.</summary>
    public ILogger Logger { get; init; } = NullLogger.Instance;
}

/// <summary>Why delivered text may be missing words, which the text cannot show.</summary>
public enum MissingWords
{
    /// <summary>The model stopped before the end of the audio. A Retry may hear it.</summary>
    ModelStoppedEarly,
    /// <summary>The recording itself has a hole, or ended before the user did.</summary>
    MicrophoneDroppedOut,
}

/// <summary>A delivered dictation may be missing words.</summary>
public sealed class WordsMissingEventArgs(MissingWords why) : EventArgs
{
    /// <summary>What lost them.</summary>
    public MissingWords Why { get; } = why;
}

/// <summary>
/// Drives dictation sessions: hotkey intents in, audio on disk, transcription,
/// insertion, and a meta.json write at every step so nothing is ever lost.
/// </summary>
/// <remarks>
/// <para>
/// Single-owner: every member must be called on the <see cref="SynchronizationContext"/>
/// passed to the constructor (the UI thread in the app). Async work resumes on
/// it, so state is only ever touched by one thread, with interleaving only at
/// awaits; the macOS app gets the same guarantee from <c>@MainActor</c>.
/// Callbacks from the audio engine arrive on other threads and are posted back.
/// </para>
/// <para>
/// Every guard that compares a session id or the current state protects
/// against a continuation that outlived its session (an Esc during a drain
/// lets the next press start a new session before the old work lands).
/// </para>
/// </remarks>
public sealed partial class DictationCoordinator : IDisposable
{
    /// <summary>Shown after a short tap, and when a tap cancels a young session.</summary>
    public const string CoachTip = "Hold to talk · tap Space while holding for hands-free";

    /// <summary>Shown when Windows privacy settings block the microphone.</summary>
    public const string MicrophoneAccessHint =
        "Microphone access is off — turn it on in Windows Settings › Privacy & security › Microphone";

    /// <summary>Shown when the microphone opens slowly, as a Bluetooth headset's does: words spoken meanwhile are lost.</summary>
    public const string StartingMicrophoneHint = "Starting your microphone…";

    /// <summary>A microphone this long without a sound is still opening. A wired one takes about 0.1 s.</summary>
    internal static readonly TimeSpan SoundExpectedWithin = TimeSpan.FromSeconds(0.3);

    /// <summary>Below this metered peak the user simply didn't speak (F9b).</summary>
    internal const float SilencePeakThreshold = 0.06f;

    /// <summary>Clips shorter than this can't contain a word and are never sent.</summary>
    internal static readonly TimeSpan MinimumSendableDuration = TimeSpan.FromSeconds(0.4);

    /// <summary>Zero frames on a hold shorter than this is a blip, not an engine failure.</summary>
    internal static readonly TimeSpan BlipHoldThreshold = TimeSpan.FromSeconds(0.8);

    /// <summary>
    /// Releasing the key a beat before the last word is finished is normal: the
    /// hand anticipates the mouth. At or above this level at key-up, capture
    /// continues until the user actually stops.
    /// </summary>
    internal const float TrailingSpeechThreshold = 0.08f;

    /// <summary>Quiet this long means they finished the word.</summary>
    internal static readonly TimeSpan TrailingQuietToStop = TimeSpan.FromSeconds(0.25);

    /// <summary>A noisy room can never hold a session open longer than this past key-up.</summary>
    internal static readonly TimeSpan TrailingCaptureCap = TimeSpan.FromSeconds(1.5);

    /// <summary>
    /// A level older than this says nothing about now: the microphone went quiet
    /// on us. Buffers run 100–400 ms, so a live one is always newer.
    /// </summary>
    internal static readonly TimeSpan LevelGoesStaleAfter = TimeSpan.FromSeconds(0.5);

    /// <summary>How often the trailing capture re-reads the level.</summary>
    internal static readonly TimeSpan TrailingPollInterval = TimeSpan.FromMilliseconds(60);

    /// <summary>
    /// How far above the measured room a level must sit to still read as speech.
    /// A room wanders a few dB either side of its floor; speech in 11 real
    /// dictations sat 15 dB and more above it (macOS, 2026-12-25).
    /// </summary>
    internal const double TrailingFloorMarginDb = 6;

    /// <summary>Speech/room separation needed before energy readings may stop the trailing capture early.</summary>
    internal const double TrailingTrustSnr = 12;

    /// <summary>A mis-estimated floor must never make ordinary speech read as quiet.</summary>
    internal const float TrailingRelativeCap = 0.30f;

    /// <summary>Nothing rose this far above the room: nobody spoke, whatever the absolute peak says.</summary>
    internal const double EmptyTranscriptSnrThreshold = 8;

    /// <summary>A discard needs both a quiet absolute peak and no separation from the room.</summary>
    internal const double DiscardSnrThreshold = 6;

    /// <summary>
    /// Sound this quiet that never varies by this much is a room, or a mic
    /// sending its own hiss, over the absolute peak gate or not: speech moves by
    /// tens of dB. Loud steady sound is still sent, in case we are wrong.
    /// </summary>
    internal const double FlatSeparationDb = 3;

    /// <summary>See <see cref="FlatSeparationDb"/>.</summary>
    internal const double FlatPeakDbfs = -40;

    /// <summary>
    /// F20: hard stop and transcribe, as on macOS. Gemini uploads are FLAC, which
    /// keeps ten minutes inside its inline-request limit; OpenAI takes WAV, and
    /// ten minutes of it (19.2 MB) is inside its 25 MB cap.
    /// </summary>
    internal static readonly TimeSpan RecordingCap = TimeSpan.FromMinutes(10);

    /// <summary>F20: soft warning, one minute before the cap.</summary>
    internal static readonly TimeSpan RecordingWarn = RecordingCap - TimeSpan.FromMinutes(1);

    /// <summary>Cancelled recordings at least this long stay recoverable in History.</summary>
    internal static readonly TimeSpan CancelKeepThreshold = TimeSpan.FromSeconds(10);

    private readonly SynchronizationContext _owner;
    private readonly DictationCoordinatorDependencies _deps;
    private readonly ILogger _log;

    /// <summary>Finalize and cancel continuations still running after the state moved on; quitting waits for them.</summary>
    private readonly Dictionary<Guid, Task> _pendingTeardowns = [];

    private ActiveSession? _session;
    private IAudioCapture? _capture;
    private CancellationTokenSource? _capTimers;

    /// <summary>The in-flight transcription and subsequent placement.</summary>
    private CancellationTokenSource? _inFlight;

    /// <summary>Quit waits for key releases and the placement receipt, never for a network reply.</summary>
    private Task _placement = Task.CompletedTask;

    /// <summary>
    /// The engine stop a finalize kicked off, still draining. An Esc in that
    /// window takes the real result from here instead of guessing a duration of
    /// zero and deleting a recording of any length.
    /// </summary>
    private (Guid SessionId, Task<AudioCaptureResult> Stop)? _pendingStop;

    /// <summary>
    /// The engine start that failed after the key was already up; the finalize
    /// waiting on that engine reports it instead of silence.
    /// </summary>
    private (Guid SessionId, (DictationFailure Failure, bool AccessDenied) Cause)? _startFailure;

    /// <summary>The engine start in progress (or done) for a session; a finalize waits for it before stopping.</summary>
    private (Guid SessionId, Task Start)? _starting;
    private CancellationTokenSource? _opening;

    /// <summary>Set once the app has asked to quit: a finalize then stops at "recorded on disk".</summary>
    private bool _isTerminating;

    /// <summary>Space-lock (or UI hands-free) that arrived while the engine was still coming up.</summary>
    private bool _pendingLockIn;
    // Physical presses are positive. Each session also gets a distinct
    // negative identity for Esc when the grammar is idle.
    private int _externalPress;
    private int? _capturePress;

    /// <summary>Published synchronously for the hook, even when its command queue is behind.</summary>
    public HotkeySession HotkeySession { get; private set; } = new(null, null);

    /// <summary>Whether speech is judged against the room, latched at key-down.</summary>
    private bool _noiseHandlingActive;

    private NoiseFloorEstimator _noiseFloor = new();
    /// <summary>The microphone has delivered sound in this session.</summary>
    private bool _isHearing;
    private float _latestLevel;
    private long _latestLevelAt;

    private DictationState _state = new Idle();
    private float _micLevel;
    private (Guid Id, string Folder, string Fallback)? _lastResult;
    private Task _secureFieldCheck = Task.CompletedTask;
    private string? _coachingHint;

    /// <summary>Creates a coordinator owned by <paramref name="owner"/>.</summary>
    public DictationCoordinator(SynchronizationContext owner, DictationCoordinatorDependencies dependencies)
    {
        ArgumentNullException.ThrowIfNull(owner);
        ArgumentNullException.ThrowIfNull(dependencies);
        _owner = owner;
        _deps = dependencies;
        _log = dependencies.Logger;
    }

    /// <summary>Raised on the owner after any observable property changes.</summary>
    public event EventHandler? Changed;

    /// <summary>Raised after every meta.json write, so the app can mirror the session into History.</summary>
    public event EventHandler<SessionUpdatedEventArgs>? SessionUpdated;

    /// <summary>Raised once a dictation's text is delivered but may be missing words.</summary>
    public event EventHandler<WordsMissingEventArgs>? WordsMissing;

    /// <summary>
    /// Raised when a session's files were deleted entirely (blips, no speech,
    /// short cancels): what History doesn't show, we don't store.
    /// </summary>
    public event EventHandler<SessionDiscardedEventArgs>? SessionDiscarded;

    /// <summary>The current session's state.</summary>
    public DictationState State => _state;

    /// <summary>The meter level for the pill, 0…1.</summary>
    public float MicLevel => _micLevel;

    /// <summary>The last inserted text, for "paste last".</summary>
    public string? LastResult
    {
        get
        {
            if (_lastResult is not { } last || !Directory.Exists(last.Folder))
            {
                return null;
            }
            // A correction or retry can supersede the words after delivery.
            // Retain a fallback for a refused write, never for a different row.
            var saved = SessionMetaFile.TryRead(last.Folder);
            return saved is null || saved.Id == last.Id ? saved?.CleanedTranscript ?? last.Fallback : null;
        }
    }

    /// <summary>A one-line hint for the pill, or null.</summary>
    public string? CoachingHint => _coachingHint;

    /// <summary>Why the last session ended with no speech; the pill's copy differs, nothing else.</summary>
    public SilenceReason LastSilenceReason { get; private set; } = SilenceReason.NoSpeech;

    /// <summary>
    /// A hands-free session whose engine is not up yet. The app needs it to
    /// treat a dictation-key press then as the stop it is.
    /// </summary>
    public bool IsHandsFreePending => _state is Warming && _pendingLockIn;

    /// <summary>The live session's folder; "Delete all" must not sweep it.</summary>
    public string? ActiveSessionFolder => _session?.Folder;

    /// <summary>Shares the path observation with the queue that takes over offline recordings.</summary>
    public RetryQueue? RetryQueue { get; set; }

    /// <summary>
    /// True while quitting now would strand audio: a live engine whose file is
    /// still open, or a stop or meta write that has not landed.
    /// </summary>
    public bool NeedsTerminationGrace => _capture is not null || _pendingTeardowns.Count > 0 || !_placement.IsCompleted;

    /// <summary>
    /// Stops timers and in-flight network work. Call after
    /// <see cref="PrepareForTerminationAsync"/>; audio on disk is untouched.
    /// </summary>
    public void Dispose()
    {
        StopCapTimers();
        _opening?.Cancel();
        _opening?.Dispose();
        _opening = null;
        _inFlight?.Cancel();
        _inFlight?.Dispose();
        _inFlight = null;
    }

    /// <summary>"Delete all History" also forgets the paste-last buffer.</summary>
    public void ClearLastResult()
    {
        AssertOnOwner();
        _lastResult = null;
        RaiseChanged();
    }

    /// <summary>
    /// Applies a hotkey intent. Returns whether it was accepted: a refused
    /// <see cref="HotkeyIntent.Begin"/> must reach the hotkey grammar (call
    /// <see cref="HotkeyProcessor.Reset"/>), or a Space-lock on the refused
    /// session strands it locked and eats the next dictation.
    /// </summary>
    public bool Handle(HotkeyIntent intent, int? press = null)
    {
        AssertOnOwner();
        if (press.HasValue)
        {
            if (intent == HotkeyIntent.Begin)
            {
                if (!HotkeySessionSync.ShouldResetGrammar(_state, IsHandsFreePending))
                {
                    _capturePress = press;
                    return true;
                }
            }
            else if (intent == HotkeyIntent.Cancel && press == _externalPress)
            {
                return Handle(HotkeyIntent.Cancel);
            }
            else if (press != _capturePress)
            {
                if (intent == HotkeyIntent.Finalize && _state is not (Warming or Recording))
                {
                    // A stale locked down-edge has no matching up to end a new capture.
                    SetCoachingHint(_state.IsAtRest ? "Recording already ended — press again to dictate" : BusyHint(_state));
                }
                return false;
            }
            else if (intent == HotkeyIntent.LockIn && (IsHandsFreePending || _state is Recording { Locked: true }))
            {
                return Handle(HotkeyIntent.Finalize);
            }
        }
        switch (intent)
        {
            case HotkeyIntent.Begin:
                return BeginSession(press);
            case HotkeyIntent.LockIn:
                // A lock arriving while the engine is still coming up must not be
                // dropped: latch it and apply it the moment the engine starts.
                if (_state is Warming)
                {
                    _pendingLockIn = true;
                    return true;
                }
                return Apply(new LockIn());
            case HotkeyIntent.Finalize:
                FinalizeSession();
                return true;
            case HotkeyIntent.Cancel:
                CancelSession(hint: null);
                return true;
            case HotkeyIntent.ShortTapHint:
                HandleShortTap();
                return true;
            case HotkeyIntent.AbortAccidental:
                HandleAccidentalChord();
                return true;
            default:
                throw new ArgumentOutOfRangeException(nameof(intent), intent, "Unknown hotkey intent.");
        }
    }

    /// <summary>Close admission before the first asynchronous shutdown step.</summary>
    public void BeginTermination()
    {
        AssertOnOwner();
        _isTerminating = true;
        _opening?.Cancel();
        _inFlight?.Cancel();
    }

    /// <summary>
    /// The app is quitting mid-dictation. Stops capture, closes the file and
    /// persists meta, then returns without waiting on the network: the recovery
    /// scanner transcribes the recorded session at next launch (F14). The
    /// caller owns the hard timeout.
    /// </summary>
    public async Task PrepareForTerminationAsync()
    {
        BeginTermination();
        if (_state is Warming or Recording)
        {
            Log.TerminatingMidSession(_log);
            FinalizeSession();
        }
        while (_pendingTeardowns.Count > 0)
        {
            await _pendingTeardowns.Values.First();
        }
        await _placement;
    }

    /// <summary>
    /// The PC locked or is going to sleep. A recording still running would
    /// carry on behind the lock screen until the ten-minute cap (hands-free),
    /// or until a key-up the hook can no longer see (held), then insert into
    /// whatever is in front after unlock. It is finalized now: what was said
    /// is kept and transcribed, and the words go to the clipboard and History,
    /// never typed, since an unlock can come before they are ready. A session
    /// already stopping or waiting for its words is left running but is
    /// copy-only too: its release can reach the owner first (the hook sees it
    /// on its way to the secure desktop, or repairs it on refresh), and the
    /// user is just as far from the window by the time the words arrive.
    /// Once placement begins, stop before the next press and keep the full text in History.
    /// </summary>
    public void WorkstationLocked()
    {
        AssertOnOwner();
        if (_state is Inserting)
        {
            _inFlight?.Cancel();
            return;
        }
        if (_state is not (Warming or Recording or Finalizing or Transcribing) || _session is not { } session)
        {
            return;
        }
        _session = session with { Context = session.Context with { CopyOnly = true } };
        // A release can already be waiting for this open. Cancel synchronously
        // before WASAPI starts streaming (Microsoft Learn, CancellationTokenSource.Cancel
        // and IAudioClient::Start, checked 2026-12-30).
        _opening?.Cancel();
        if (_state is Warming or Recording)
        {
            Log.LockedMidSession(_log);
            FinalizeSession();
        }
    }

    // Accidental chords and short taps are context-sensitive: a stray key must
    // never destroy someone else's session.
    //  - hands-free recording (or hands-free still warming): it is a stop gesture, finalize
    //  - the press's own young session: cancel
    //  - a session in flight: ignore; the transcript is sacred
    private void HandleAccidentalChord()
    {
        switch (_state)
        {
            case Recording { Locked: true }:
            case Warming when _pendingLockIn:
                FinalizeSession();
                break;
            case Warming or Recording:
                CancelSession(hint: null);
                break;
            case Finalizing or Transcribing or Inserting:
                Log.IgnoredInFlight(_log, "accidental chord");
                break;
        }
    }

    private void HandleShortTap()
    {
        switch (_state)
        {
            case Recording { Locked: true }:
            case Warming when _pendingLockIn:
                FinalizeSession();
                break;
            case Warming or Recording:
                CancelSession(hint: CoachTip);
                break;
            case Finalizing or Transcribing or Inserting:
                Log.IgnoredInFlight(_log, "short tap");
                break;
            default:
                SetCoachingHint(CoachTip);
                break;
        }
    }

    /// <summary>
    /// What to tell someone who pressed the key while the previous dictation was
    /// still finishing. Named by what the app is doing, because "busy" on its own
    /// reads as a bug.
    /// </summary>
    internal static string BusyHint(DictationState state) => state switch
    {
        Transcribing => "Still transcribing the last one — one moment",
        Inserting => "Still placing the last one — one moment",
        Finalizing => "Still finishing the last one — one moment",
        _ => "One moment — the last dictation hasn't finished",
    };

    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "Selection callbacks are platform adapters. Refuse capture and finish the press on any failure.")]
    private bool BeginSession(int? press)
    {
        if (_isTerminating)
        {
            SetCoachingHint("Can’t start dictation while quitting");
            return false;
        }
        if (!_state.IsAtRest)
        {
            Log.BeginIgnoredActive(_log, _state);
            // Say so. This used to return silently: no earcon, no notice, no
            // History row — the user spoke a whole sentence into a dictation that
            // was never recording, and nothing anywhere said why. §2 of
            // product-reliability forbids exactly that.
            SetCoachingHint(BusyHint(_state));
            return false;
        }
        // F18: never record over a secure field.
        if (_deps.BeginRefusal() is string refusal)
        {
            SetCoachingHint(refusal);
            Log.BeginRefused(_log);
            return false;
        }
        _capturePress = press;
        _externalPress--;
        _coachingHint = null;
        _pendingLockIn = false; // never inherit a stale latch from a dead session
        _startFailure = null;
        _starting = null;
        // The machine takes a terminal state straight to Warming, so there is no
        // longer an assignment here reaching around it.
        Apply(new HotkeyBegin());

        TranscriptionSelection? selection;
        DictationContext context;
        try
        {
            selection = _deps.CurrentSelection?.Invoke();
            context = _deps.ContextProvider() with
            {
                Provider = selection?.Provider ?? _deps.CurrentProvider?.Invoke(),
                Selection = selection,
            };
        }
        catch (Exception)
        {
            // A failed choice must never open the microphone with a fallback destination.
            Log.SelectionFailed(_log);
            _coachingHint = "Couldn’t start recording. Check Settings › Transcription and try again.";
            Apply(new EngineFailed(DictationFailure.BadRequest));
            return false;
        }

        var id = Guid.NewGuid();
        var startedAt = _deps.Time.GetUtcNow();
        string folder;
        try
        {
            folder = _deps.Layout.MakeSessionFolder(id, startedAt);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // The only failure here is the session folder: a full or read-only
            // volume. "Mic didn't start" would send the user after the wrong problem (F22).
            Log.SessionFolderFailed(_log, e);
            Apply(new EngineFailed(DictationFailure.Storage));
            return false;
        }

        var meta = new SessionMeta
        {
            Id = id,
            RunId = SessionMeta.CurrentRunId,
            RequiresRecoveryPermit = true,
            StartedAt = startedAt,
            Status = SessionStatus.Recording,
            TargetProcessName = context.TargetProcessName,
            TargetAppName = context.TargetAppName,
            Provider = context.Provider?.StableId(),
        };
        if (selection is not null)
        {
            meta = meta.Bind(selection);
        }
        _session = new ActiveSession(id, folder, startedAt, context, meta);
        // Written, not announced: History lists a session once it has audio.
        WriteMeta(_session);
        GatherScreenTerms(id, context);
        _secureFieldCheck = ProbeSecureFieldAsync(id, context, CancellationToken.None);
        // A completed probe can cancel inline before there is an engine to stop.
        if (_session?.Id != id || _state is not Warming)
        {
            return false;
        }

        _noiseFloor = new NoiseFloorEstimator();
        // Reset with it. A stale level from the PREVIOUS dictation reads as "still
        // speaking" at key-up, so a blip after a loud sentence held finalization
        // for the whole trailing-capture cap before anything new had been metered.
        _latestLevel = 0;
        _isHearing = false;
        _noiseHandlingActive = _deps.NoiseHandlingEnabled();

        var capture = _deps.AudioFactory();
        _capture = capture;
        WireCaptureEvents(capture, id);

        // Capture starts before the grammar classifies the press, so t=0 audio is
        // never lost. Deferred one turn of the owner's loop so the key press is
        // acknowledged on screen before any device work begins.
        _owner.Post(_ => _ = StartCaptureIfStillWarmingAsync(capture, id, folder), null);
        _ = SayIfMicrophoneIsSlowAsync(id);
        RaiseChanged();
        return true;
    }

    private void WireCaptureEvents(IAudioCapture capture, Guid sessionId)
    {
        capture.LevelChanged += (_, e) => _owner.Post(_ =>
        {
            // A late level from a previous session's draining engine must not
            // feed this session's room estimate.
            if (_session?.Id == sessionId)
            {
                _isHearing = true;
                ForgetStartingHint();
                IngestLevel(e.Level, updatingMeter: ReferenceEquals(_capture, capture));
            }
        }, null);
        capture.DeviceChanged += (_, e) => _owner.Post(_ =>
        {
            Log.DeviceChanged(_log, e.Message);
            // A mid-recording mic switch must be visible: a headset auto-connecting
            // changes what is being recorded.
            if (_session?.Id == sessionId && _state is Recording)
            {
                SetCoachingHint(e.Message);
            }
        }, null);
        // Identity-guarded: an engine still stopping for the previous session
        // must not be able to finalize this one.
        capture.WriteFailed += (_, _) => _owner.Post(_ =>
        {
            if (_session?.Id == sessionId && ReferenceEquals(_capture, capture))
            {
                HandleWriteFailure();
            }
        }, null);
        capture.EngineDied += (_, e) => _owner.Post(_ =>
        {
            if (_session?.Id == sessionId && ReferenceEquals(_capture, capture))
            {
                HandleEngineDeath(e.Message);
            }
        }, null);
    }

    /// <summary>
    /// "Listening" is only true once sound arrives. A headset can take the best
    /// part of a second after the key goes down, and the opening words are lost.
    /// </summary>
    private async Task SayIfMicrophoneIsSlowAsync(Guid sessionId)
    {
        await Task.Delay(SoundExpectedWithin, _deps.Time);
        if (_session?.Id == sessionId && !_isHearing && _coachingHint is null && _state is Warming or Recording)
        {
            SetCoachingHint(StartingMicrophoneHint);
        }
    }

    private void ForgetStartingHint()
    {
        if (_coachingHint == StartingMicrophoneHint)
        {
            SetCoachingHint(null);
        }
    }

    private async Task ProbeSecureFieldAsync(Guid sessionId, DictationContext context, CancellationToken cancellationToken)
    {
        var secure = false;
        if (_deps.SecureFieldProbe is { } probe)
        {
            try
            {
                // UI Automation runs off the owner and bounds its own wait. The
                // insertion ladder checks focus separately at delivery.
                secure = await probe(context, cancellationToken);
            }
            catch (Exception e) when (e is not OperationCanceledException)
            {
                Log.SecureFieldProbeFailed(_log, e);
            }
        }
        if (_isTerminating || _session is not { } session || session.Id != sessionId
            || _state is not (Warming or Recording or Finalizing or Transcribing))
        {
            return;
        }
        if (!secure)
        {
            // A crash before the verdict must not grant an automatic upload.
            SetRecoveryPermit(session, true);
            return;
        }
        Log.SecureFieldRefused(_log);
        _session = session with { InSecureField = true };
        CancelSession(_deps.SecureFieldHint);
    }

    private void GatherScreenTerms(Guid sessionId, DictationContext context)
    {
        if (_deps.ScreenTerms is not { } screenTerms)
        {
            return;
        }
        _ = GatherAsync();

        async Task GatherAsync()
        {
            try
            {
                var terms = await screenTerms(context, CancellationToken.None);
                if (terms.Count > 0 && _session is { } session && session.Id == sessionId)
                {
                    _session = session with { Context = session.Context with { ScreenTerms = terms } };
                }
            }
            catch (Exception e) when (e is not OperationCanceledException)
            {
                // Hints are best-effort; a failed screen read costs the hints, never the words.
                Log.ScreenTermsFailed(_log, e);
            }
        }
    }

    /// <summary>
    /// The deferred half of <see cref="BeginSession"/>. The session may already be
    /// gone (Esc while warming, a blip release): starting the mic then would
    /// record with no session to own the audio.
    /// </summary>
    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "Unawaited: whatever the engine throws while starting must end the session, not vanish.")]
    private async Task StartCaptureIfStillWarmingAsync(IAudioCapture capture, Guid sessionId, string folder)
    {
        if (_isTerminating || !IsStillWarming(capture, sessionId))
        {
            Log.EngineStartSkipped(_log);
            return;
        }
        using var opening = new CancellationTokenSource();
        _opening = opening;
        try
        {
            var start = capture.StartAsync(FileLayout.AudioPcm(folder), cancellationToken: opening.Token);
            _starting = (sessionId, start);
            await start;
        }
        catch (OperationCanceledException) when (opening.IsCancellationRequested)
        {
            return; // the stop still owns the file and any captured audio
        }
        catch (Exception error) when (!IsStillWarming(capture, sessionId))
        {
            // The session already ended: Esc stopped this engine, or a release
            // left a finalize waiting on this start, which reports the failure.
            Log.EngineStartFailed(_log, error);
            return;
        }
        catch (Exception error)
        {
            Log.EngineStartFailed(_log, error);
            ForgetStartingHint();
            var (failure, accessDenied) = StartFailure(error);
            if (accessDenied)
            {
                // The failure alone would say "mic didn't start"; say where the switch is.
                _coachingHint = MicrophoneAccessHint;
            }
            Apply(new EngineFailed(failure));
            _capture = null;
            var failed = _session;
            _session = null;
            RaiseChanged();
            // The engine still holds audio.pcm open, and Windows will not delete
            // an open file: discarding before the release leaves the folder
            // behind with a "recording" meta.json, and the next launch takes that
            // for the most recent interrupted session — it uploads the empty
            // audio and drops a real interruption to a manual retry. Tracked, so
            // quitting inside the device's drain waits for the folder to go.
            TrackTeardown(() => ReleaseFailedEngineThenDiscardAsync(capture, failed));
            return;
        }
        finally
        {
            if (ReferenceEquals(_opening, opening))
            {
                _opening = null;
            }
        }
        if (_isTerminating || !IsStillWarming(capture, sessionId))
        {
            return; // ended while the device opened; whoever ended it stops the engine
        }
        Apply(new EngineStarted());
        if (_pendingLockIn)
        {
            _pendingLockIn = false;
            Apply(new LockIn());
        }
        StartCapTimers();
    }

    /// <summary>
    /// Honest taxonomy: "mic didn't start" is wrong advice on a PC with no input
    /// device at all. Nothing was captured, so there is nothing to store: a
    /// Failed row with a dead-end Retry would be a lie.
    /// </summary>
    private static (DictationFailure Failure, bool AccessDenied) StartFailure(Exception error)
    {
        var e = error as AudioCaptureException
            ?? new AudioCaptureException(AudioCaptureError.EngineFailed, "The microphone did not start.", error);
        var failure = e.Error switch
        {
            AudioCaptureError.NoMicrophone => DictationFailure.NoMicrophone,
            AudioCaptureError.Storage => DictationFailure.Storage,
            _ => DictationFailure.Audio,
        };
        return (failure, e.Error == AudioCaptureError.AccessDenied);
    }

    private bool IsStillWarming(IAudioCapture capture, Guid sessionId) =>
        _session?.Id == sessionId && ReferenceEquals(_capture, capture) && _state is Warming;

    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "Releasing an engine that already failed: any error is logged and must not mask the original failure.")]
    private async Task ReleaseFailedEngineThenDiscardAsync(IAudioCapture capture, ActiveSession? session)
    {
        try
        {
            await capture.StopAsync();
        }
        catch (Exception e)
        {
            Log.EngineReleaseFailed(_log, e);
        }
        // The stop closed the audio file, so the folder can go now. Back on the
        // owner thread: the await captured its context.
        DiscardArtifacts(session);
    }

    private void StartCapTimers()
    {
        _capTimers?.Cancel();
        _capTimers?.Dispose();
        _capTimers = new CancellationTokenSource();
        _ = RunCapTimersAsync(_capTimers.Token);
    }

    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "Unawaited: an exception would otherwise be lost as an unobserved task exception.")]
    private async Task RunCapTimersAsync(CancellationToken token)
    {
        try
        {
            await Task.Delay(RecordingWarn, _deps.Time, token);
            token.ThrowIfCancellationRequested();
            if (_state is Recording)
            {
                SetCoachingHint($"One minute left — {(int)RecordingCap.TotalMinutes}-minute limit");
            }
            await Task.Delay(RecordingCap - RecordingWarn, _deps.Time, token);
            token.ThrowIfCancellationRequested();
            if (_state is Recording)
            {
                Log.RecordingCapReached(_log);
                FinalizeSession();
            }
        }
        catch (OperationCanceledException)
        {
            // The session ended first.
        }
        catch (Exception e)
        {
            // Nothing awaits the timers; a failure here must not vanish unobserved.
            Log.CapTimerFailed(_log, e);
        }
    }

    private void StopCapTimers()
    {
        _capTimers?.Cancel();
        _capTimers?.Dispose();
        _capTimers = null;
    }

    private void HandleWriteFailure()
    {
        // The writer and pump can publish a terminal fault before the owner's
        // startup continuation runs. StopRecording already accepts Warming.
        if (_state is not (Warming or Recording))
        {
            return;
        }
        Log.WriteFailure(_log);
        UpdateMeta(meta => meta with { ErrorCode = "disk_write" });
        // F22: degrade loudly. A pill stopping on its own with no reason reads as
        // a crash, and the next dictation would hit the same disk.
        SetCoachingHint("Disk problem — dictating what was captured");
        FinalizeSession(microphoneIsLive: false);
    }

    /// <summary>
    /// The engine died and could not be revived: a pill that keeps "listening"
    /// while nothing records loses every word after the seam.
    /// </summary>
    private void HandleEngineDeath(string message)
    {
        if (_state is not (Warming or Recording))
        {
            return;
        }
        Log.EngineDied(_log, message);
        UpdateMeta(meta => meta with { ErrorCode = "engine_died" });
        SetCoachingHint($"{message} — dictating what was captured");
        FinalizeSession(microphoneIsLive: false);
    }

    /// <summary>The one place levels enter the coordinator.</summary>
    private void IngestLevel(float level, bool updatingMeter)
    {
        _latestLevel = level;
        _latestLevelAt = _deps.Time.GetTimestamp();
        _noiseFloor.Ingest(level);
        if (updatingMeter)
        {
            _micLevel = AudioLevelCurve.Meter(level);
            RaiseChanged();
        }
    }

    /// <summary>
    /// The level below which the user has stopped talking. Absolute by default;
    /// with noise handling on it rises to sit just above a loud room, but
    /// only upward, and only once the session has shown it can tell speech from
    /// the room at all. Without that separation, run to the cap rather than
    /// risk clipping a word.
    /// </summary>
    private float CurrentTrailingThreshold()
    {
        if (!_noiseHandlingActive
            || _noiseFloor.FloorDb is not double floorDb
            || _noiseFloor.MeasuredSnr is not double snr
            || snr < TrailingTrustSnr)
        {
            return TrailingSpeechThreshold;
        }
        var target = floorDb + TrailingFloorMarginDb;
        var relative = AudioLevelCurve.LevelFromRms((float)Math.Pow(10, target / 20));
        return Math.Min(TrailingRelativeCap, Math.Max(TrailingSpeechThreshold, relative));
    }

    /// <param name="microphoneIsLive">
    /// False when capture itself broke: there is no more speech to wait for,
    /// whatever the last level said.
    /// </param>
    private void FinalizeSession(bool microphoneIsLive = true)
    {
        if (_session is not { } session)
        {
            return;
        }
        // The machine decides first; side effects only on an accepted finalize. A
        // second stop while a session is in flight must not stop capture or clobber meta.
        if (!Apply(new StopRecording()))
        {
            return;
        }
        StopCapTimers();
        ForgetStartingHint();
        // Hand the engine off and release it: stopping drains the in-flight buffer
        // and tears the device down, which must not hold up the owner thread. The
        // pill already shows finalizing.
        var engine = _capture;
        _capture = null;
        var wasSpeaking = microphoneIsLive && !_isTerminating && _latestLevel >= CurrentTrailingThreshold();
        _micLevel = 0;
        RaiseChanged();

        var sessionId = session.Id;
        // Its own task so an Esc landing mid-drain can await the same result
        // (see CancelSession) rather than guess a duration of zero.
        var stop = StopEngineAsync(engine, session, wasSpeaking);
        _pendingStop = (sessionId, stop);
        TrackTeardown(async () => CompleteFinalize(sessionId, await stop));
    }

    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "Never lose words: whatever the engine throws, the session is judged by the audio already on disk.")]
    private async Task<AudioCaptureResult> StopEngineAsync(IAudioCapture? engine, ActiveSession session, bool wasSpeaking)
    {
        if (engine is null)
        {
            return new AudioCaptureResult(0, TimeSpan.Zero, []);
        }
        if (_starting is { } starting && starting.SessionId == session.Id && !starting.Start.IsCompleted)
        {
            // Released while the device was still opening. Stopping a half-open
            // engine races its start; and if the start fails, that failure (no
            // microphone, access off) is why there is no audio, not silence.
            await Task.WhenAny(starting.Start);
        }
        if (_starting is { Start.IsFaulted: true } failed && failed.SessionId == session.Id)
        {
            _startFailure = (session.Id, StartFailure(failed.Start.Exception.InnerException ?? failed.Start.Exception));
        }
        if (wasSpeaking)
        {
            await CaptureTrailingSpeechAsync(session.Id);
        }
        try
        {
            return await engine.StopAsync();
        }
        catch (Exception e)
        {
            // Whatever reached disk is still there; judge the session by its file.
            // This session's, not the current one: an Esc during the drain lets
            // the next press own _session before the stop fails.
            Log.EngineStopFailed(_log, e);
            var duration = FileLayout.EstimatedDuration(FileLayout.AudioPcm(session.Folder));
            var frames = (long)((duration?.TotalSeconds ?? 0) * FileLayout.SampleRate);
            return new AudioCaptureResult(frames, duration ?? TimeSpan.Zero, [duration?.TotalSeconds ?? 0], PeakIsTrustworthy: false);
        }
    }

    /// <summary>Keep the mic open past key-up until the user actually stops talking, capped.</summary>
    private async Task CaptureTrailingSpeechAsync(Guid sessionId)
    {
        var start = _deps.Time.GetTimestamp();
        long? quietSince = null;
        while (_deps.Time.GetElapsedTime(start) < TrailingCaptureCap)
        {
            await Task.Delay(TrailingPollInterval, _deps.Time);
            // Esc while we wait: the user is done, whatever the meter says.
            if (_session?.Id != sessionId || _state is not Finalizing || _isTerminating)
            {
                break;
            }
            if (_latestLevel < CurrentTrailingThreshold()
                || _deps.Time.GetElapsedTime(_latestLevelAt) > LevelGoesStaleAfter)
            {
                quietSince ??= _deps.Time.GetTimestamp();
                if (_deps.Time.GetElapsedTime(quietSince.Value) >= TrailingQuietToStop)
                {
                    break;
                }
            }
            else
            {
                quietSince = null;
            }
        }
        var carried = _deps.Time.GetElapsedTime(start);
        Log.CarriedCapture(_log, carried.TotalMilliseconds);
    }

    private void CompleteFinalize(Guid sessionId, AudioCaptureResult result)
    {
        if (_pendingStop?.SessionId == sessionId)
        {
            _pendingStop = null;
        }
        // An Esc during the drain moved the state to cancelled, which lets the next
        // press start a new session before this runs. This session's bookkeeping
        // belongs to the cancel path.
        if (_session is not { } session || session.Id != sessionId || _state is not Finalizing)
        {
            Log.FinalizeCompletionDropped(_log);
            return;
        }

        var heldFor = _deps.Time.GetUtcNow() - session.StartedAt;
        if (_startFailure is { } startFailure && startFailure.SessionId == sessionId)
        {
            _startFailure = null;
            if (startFailure.Cause.AccessDenied)
            {
                _coachingHint = MicrophoneAccessHint;
            }
            Apply(new EngineFailed(startFailure.Cause.Failure));
            DiscardArtifacts(session);
            _session = null;
            RaiseChanged();
            return;
        }
        if (result.FramesWritten <= 0)
        {
            if (heldFor < BlipHoldThreshold && session.Meta.ErrorCode is not ("engine_died" or "disk_write"))
            {
                // Released before the first buffer landed: not an error, and not
                // worth storing.
                EndSilently(session);
                return;
            }
            // Zero frames: nothing a Retry could ever transcribe. Show the error,
            // store no dead-end row.
            Apply(new NoAudioCaptured());
            DiscardArtifacts(session);
            _session = null;
            RaiseChanged();
            return;
        }

        // Only meaningful together: a peak with no floor says nothing about the room.
        var roomFloorDb = _noiseFloor.FloorDb;
        double? speechPeakDb = roomFloorDb is null ? null : _noiseFloor.PeakDb;
        var separation = _noiseFloor.MeasuredSnr;
        session = session with
        {
            PeakLevel = result.PeakLevel,
            PeakIsTrustworthy = result.PeakIsTrustworthy,
            RoseAboveRoom = separation >= DiscardSnrThreshold,
        };
        _session = session;
        UpdateMeta(meta => meta with
        {
            Status = SessionStatus.Recorded,
            AudioDurationSeconds = result.Duration.TotalSeconds,
            GapMarkers = result.GapMarkers,
            CaptureInterrupted = result.LostOpeningAudio || meta.ErrorCode is "engine_died" or "disk_write",
            // Recorded unconditionally: this is the data that will calibrate the thresholds.
            NoiseFloorDbfs = roomFloorDb,
            SpeechPeakDbfs = speechPeakDb,
        });
        if (roomFloorDb is double floor && speechPeakDb is double peak && separation is double snr)
        {
            Log.RoomMeasured(_log, floor, peak, snr, _noiseHandlingActive);
        }

        // Micro-clips can't contain a word: classify locally, never upload.
        if (result.Duration < MinimumSendableDuration)
        {
            // A long hold that left almost nothing and a gap marker: the mic
            // dropped out. Silence would blame the user.
            if (heldFor >= BlipHoldThreshold && result.GapMarkers.Count > 0)
            {
                Apply(new NoAudioCaptured());
                DiscardArtifacts(session);
                _session = null;
                RaiseChanged();
                return;
            }
            EndSilently(session);
            return;
        }
        // Digital silence (muted mic) can't transcribe either. Every extra clause
        // can only prevent a discard: unmeasured loudness uploads (a wasted request
        // costs a fraction of a cent, a discard costs the words), an unmeasured
        // room uploads, and a quiet peak that rose above the room is soft speech.
        if (!result.PeakIsTrustworthy)
        {
            Log.PeakUnmeasured(_log);
        }
        else if (result.PeakLevel < SilencePeakThreshold && separation is not null && !session.RoseAboveRoom)
        {
            EndSilently(session);
            return;
        }
        else if (separation < FlatSeparationDb && AudioLevelCurve.DbfsFromLevel(result.PeakLevel) < FlatPeakDbfs)
        {
            Log.NothingRoseAboveRoom(_log);
            EndSilently(session);
            return;
        }
        // Quitting: meta says recorded and the file is closed, which is everything
        // the recovery scanner needs. An upload now would race the process exit,
        // and its insertion would land in whatever app is in front.
        if (_isTerminating)
        {
            Log.SavedForNextLaunch(_log);
            return;
        }
        if (!Apply(new AudioFinalized()))
        {
            return;
        }

        // Anything still holding the old token belongs to a session that is
        // over; left running, a stale on-device run keeps the model's gate.
        _inFlight?.Cancel();
        _inFlight?.Dispose();
        _inFlight = new CancellationTokenSource();
        _ = TranscribeAsync(session, result.Duration, _deps.Time.GetTimestamp(), _inFlight.Token);
    }

    private void EndSilently(ActiveSession session)
    {
        LastSilenceReason = SilenceReason.NoSpeech;
        Apply(new SilenceOnly());
        DiscardArtifacts(session);
        _session = null;
        RaiseChanged();
    }

    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "Never lose words: any transcription failure must become a terminal, retryable status.")]
    private async Task TranscribeAsync(ActiveSession session, TimeSpan duration, long startedAt, CancellationToken token)
    {
        // Nothing awaits this task, so every failure, including one while
        // completing (a History write, an observer), must end in a terminal state here.
        var generation = RetryQueue?.ConnectionGeneration;
        try
        {
            // Offline parking would also authorize a later upload. Await the
            // key-down verdict before either path, even on a very short press.
            await _secureFieldCheck.WaitAsync(token);
            token.ThrowIfCancellationRequested();
            if (_isTerminating || _session?.Id != session.Id)
            {
                return;
            }
            if (session.Context.Provider?.RunsOnThisPc() == false && RetryQueue?.IsOnline == false)
            {
                throw new TranscriptionException(TranscriptionErrorKind.Offline);
            }
            var result = await _deps.Transcription.TranscribeAsync(
                FileLayout.AudioPcm(session.Folder), duration, CurrentContext(session), token);
            if (!token.IsCancellationRequested)
            {
                _placement = CompleteTranscriptionAsync(session.Id, result, startedAt, token);
                await _placement;
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested)
        {
        }
        catch (Exception e)
        {
            if (!token.IsCancellationRequested)
            {
                FailTranscription(session.Id, e, generation);
            }
        }
    }

    /// <summary>The context with the latest screen terms, which may have landed while the user spoke.</summary>
    private DictationContext CurrentContext(ActiveSession session) =>
        _session?.Id == session.Id ? _session.Context : session.Context;

    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "Never lose words: an inserter bug leaves the full text in History.")]
    private async Task CompleteTranscriptionAsync(Guid sessionId, TranscriptionResult result, long startedAt, CancellationToken token)
    {
        if (_session is not { } session || session.Id != sessionId)
        {
            return; // stale completion
        }
        MissingWords? missing = result.IsPartial ? MissingWords.ModelStoppedEarly
            : session.Meta.HasCaptureLoss ? MissingWords.MicrophoneDroppedOut
            : null;
        UpdateMeta(meta => meta with
        {
            RawTranscript = result.RawTranscript,
            CleanedTranscript = result.CleanedTranscript,
            ModelId = result.ModelId,
            ErrorCode = meta.TranscriptCode(result.IsPartial),
            Status = SessionStatus.Transcribing,
        });
        Apply(new TranscriptReady());

        InsertionOutcome outcome;
        try
        {
            token.ThrowIfCancellationRequested();
            outcome = await _deps.Insertion.InsertAsync(result.CleanedTranscript, CurrentContext(session), token);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested)
        {
            outcome = InsertionOutcome.FrontmostChanged;
        }
        catch (Exception e)
        {
            // An exception provides no receipt for the clipboard write.
            Log.InsertionFailed(_log, e);
            outcome = InsertionOutcome.FrontmostChanged;
        }
        var pipelineSeconds = _deps.Time.GetElapsedTime(startedAt).TotalSeconds;
        var (status, @event) = outcome switch
        {
            InsertionOutcome.Inserted => (SessionStatus.Inserted, (DictationEvent)new DictationEvent.Inserted()),
            InsertionOutcome.FrontmostChanged => (SessionStatus.AwaitingChip, new FrontmostChangedAwaitingChip()),
            InsertionOutcome.FellBackToClipboard => (SessionStatus.CopiedToClipboard, new InsertionFellBackToClipboard()),
            InsertionOutcome.BlockedSecureField => (SessionStatus.HeldSecure, new InsertionBlockedSecure()),
            _ => throw new InvalidOperationException($"Unknown insertion outcome {outcome}."),
        };
        // Inserting has no failure exit (the text exists and History has it),
        // so nothing may stand between the outcome and its transition.
        _lastResult = (session.Id, session.Folder, result.CleanedTranscript);
        try
        {
            HistoryStore.WithCurrentMeta(session.Folder, saved =>
            {
                if (!Directory.Exists(session.Folder))
                {
                    return null;
                }
                // An edit wins. If the first write failed, keep the words in memory.
                UpdateMeta(meta => (saved?.RawTranscript is null ? meta : saved) with
                {
                    Status = status,
                    PipelineSeconds = pipelineSeconds,
                });
                return _session?.Meta.CleanedTranscript;
            });
        }
        catch (Exception e)
        {
            Log.OutcomeWriteFailed(_log, e);
        }
        Apply(@event);
        _session = null;
        RaiseChanged();
        if (missing is { } why)
        {
            Raise(WordsMissing, new WordsMissingEventArgs(why));
        }
    }

    private void FailTranscription(Guid sessionId, Exception error, int? generation)
    {
        if (_session is not { } session || session.Id != sessionId)
        {
            return;
        }
        var kind = (error as TranscriptionException)?.Kind;

        if (kind == TranscriptionErrorKind.NoSpeech)
        {
            // The detector is the authority on whether anyone spoke, and it only
            // answers when it ran: the energy heuristics below are for when it did not.
            EndSilently(session);
            return;
        }
        if (error is TranscriptionException { Kind: TranscriptionErrorKind.EmptyTranscript, HasSpeechEvidence: false }
            && HandleEmptyTranscript(session))
        {
            return;
        }
        // Offline is not a failure: the audio queues and drains on reconnect (F1).
        if (kind == TranscriptionErrorKind.Offline)
        {
            UpdateMeta(meta => meta with { Status = SessionStatus.QueuedForRetry, ErrorCode = "offline" });
            Apply(new DictationEvent.QueuedForRetry());
            _session = null;
            if (generation is { } before)
            {
                RetryQueue?.DidPark(sessionId, before);
            }
            RaiseChanged();
            return;
        }
        if (error is not TranscriptionException)
        {
            Log.UnexpectedTranscriptionError(_log, error);
        }
        var mapping = FailureMapping.From(error);
        UpdateMeta(meta => meta with
        {
            Status = SessionStatus.Failed,
            ErrorCode = mapping.ErrorCode,
            ErrorMessage = mapping.Detail,
            RetryNotBefore = (error as TranscriptionException)?.RetryNotBefore,
            LastRetryAt = kind == TranscriptionErrorKind.RateLimitedDaily ? _deps.Time.GetUtcNow() : null,
        });
        Apply(new TranscriptFailed(mapping.Failure));
        _session = null;
        RaiseChanged();
    }

    /// <summary>
    /// An empty transcript is silence or a failure, judged by audio energy, not
    /// duration: a long quiet hold is "no speech", never "failed" (F9b), while
    /// speech energy with no transcript is a real, retryable failure (F9a).
    /// Returns whether the session was settled as silence.
    /// </summary>
    private bool HandleEmptyTranscript(ActiveSession session)
    {
        var duration = TimeSpan.FromSeconds(session.Meta.AudioDurationSeconds ?? 0);
        // Judged on the same evidence that let the clip upload: one sent because it
        // rose above the room, or because its loudness was never measured, is
        // speech we failed to transcribe.
        var quietByEnergy = session.PeakIsTrustworthy && session.PeakLevel < SilencePeakThreshold && !session.RoseAboveRoom;
        if (quietByEnergy || duration < TranscriptionRetry.SecondChanceMinimum)
        {
            EndSilently(session);
            return true;
        }
        // A loud room with nothing rising above it. The model is right that there is
        // no speech, and calling it a failure hands the user a Retry that can never
        // succeed. Classify honestly, but keep the recording: a high absolute peak
        // means the judgement could be wrong. Status stays "failed" (not "silent")
        // so the row is visible and its audio is not purged.
        if (_noiseHandlingActive && _noiseFloor.MeasuredSnr is double snr && snr < EmptyTranscriptSnrThreshold)
        {
            Log.EmptyTranscriptInNoise(_log, snr);
            UpdateMeta(meta => meta with { Status = SessionStatus.Failed, ErrorCode = "tooNoisy" });
            LastSilenceReason = SilenceReason.TooNoisy;
            Apply(new SilenceOnly());
            _session = null;
            RaiseChanged();
            return true;
        }
        return false;
    }

    private void CancelSession(string? hint)
    {
        // The machine decides first; side effects only on an accepted cancel.
        if (!Apply(new Cancel()))
        {
            SetCoachingHint(hint);
            return;
        }
        _opening?.Cancel();
        _inFlight?.Cancel(); // stop the network work too
        _inFlight?.Dispose();
        _inFlight = null;
        _micLevel = 0;
        StopCapTimers();
        _coachingHint = hint; // feedback is immediate; the bookkeeping can wait
        RaiseChanged();
        if (_session is not { } cancelled)
        {
            return;
        }
        // Wall clock is the last resort: keeping is the safe direction, and every
        // real path below has a measured duration.
        var heldFor = _deps.Time.GetUtcNow() - cancelled.StartedAt;

        // Stopping drains the device, so the keep-or-discard decision (which needs
        // the real recorded duration) completes after it.
        if (_capture is { } engine)
        {
            _capture = null;
            TrackTeardown(async () => CompleteCancel(cancelled, await StopForCancelAsync(engine), heldFor));
            return;
        }
        // Esc while finalizing: the engine was already handed off and nothing is
        // persisted yet. Wait for the stop that is draining it.
        if (_pendingStop is { } pending && pending.SessionId == cancelled.Id)
        {
            _pendingStop = null;
            TrackTeardown(async () => CompleteCancel(cancelled, await pending.Stop, heldFor));
            return;
        }
        CompleteCancel(cancelled, result: null, heldFor);
    }

    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "A cancel must finish whatever the engine throws while stopping.")]
    private async Task<AudioCaptureResult?> StopForCancelAsync(IAudioCapture engine)
    {
        try
        {
            return await engine.StopAsync();
        }
        catch (Exception e)
        {
            Log.EngineStopFailed(_log, e);
            return null;
        }
    }

    /// <summary>
    /// Works on the snapshot taken at Esc, never on the current session: the stop
    /// it waited on can outlast the cancel, and by then the next press may own
    /// the current session.
    /// </summary>
    private void CompleteCancel(ActiveSession cancelled, AudioCaptureResult? result, TimeSpan heldFor)
    {
        // Post-finalize cancels have no live capture: fall back to the duration
        // finalize already persisted, or Esc during transcription reads zero and
        // destroys a recording of any length.
        var duration = result?.Duration
            ?? (cancelled.Meta.AudioDurationSeconds is double seconds ? TimeSpan.FromSeconds(seconds) : heldFor);
        var hasTranscript = cancelled.Meta.RawTranscript is not null;
        // A recording of a password field is never kept, whatever its length.
        if (!cancelled.InSecureField && (hasTranscript || duration >= CancelKeepThreshold))
        {
            // Long cancels stay recoverable: History shows them with Retry.
            var meta = cancelled.Meta with
            {
                Status = SessionStatus.Cancelled,
                AudioDurationSeconds = cancelled.Meta.AudioDurationSeconds ?? duration.TotalSeconds,
            };
            PersistMeta(cancelled with { Meta = meta });
        }
        else
        {
            // Blips and short deliberate cancels leave no trace: the pill already
            // gave feedback, and hidden audio is pure liability.
            DiscardArtifacts(cancelled);
        }
        if (_session?.Id == cancelled.Id)
        {
            _session = null;
            RaiseChanged();
        }
    }

    /// <summary>Runs a continuation that outlives the state change, tracked so quitting can wait for it.</summary>
    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "Teardown runs unobserved; an error is logged rather than lost as an unobserved task exception.")]
    private void TrackTeardown(Func<Task> work)
    {
        var token = Guid.NewGuid();
        _pendingTeardowns[token] = RunAsync();

        async Task RunAsync()
        {
            // Yield first so the task is registered before any of it runs.
            await Task.Yield();
            try
            {
                await work();
            }
            catch (Exception e)
            {
                Log.TeardownFailed(_log, e);
            }
            finally
            {
                _pendingTeardowns.Remove(token);
            }
        }
    }

    private void DiscardArtifacts(ActiveSession? session)
    {
        if (session is null)
        {
            return;
        }
        try
        {
            Directory.Delete(session.Folder, recursive: true);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // Windows will not delete a file that is still open. What is left
            // must not read as "recording" (the next launch would take it for
            // an interruption and upload it) or have no meta at all (reindex
            // would salvage it as a lost dictation): it is marked as a discard
            // the next reindex finishes.
            Log.DiscardFailed(_log, e);
            WriteMeta(session with
            {
                Meta = session.Meta with { Status = SessionStatus.Cancelled, ErrorCode = SessionMetaFile.DiscardedCode },
            });
        }
        Raise(SessionDiscarded, new SessionDiscardedEventArgs(session.Id));
    }

    private bool Apply(DictationEvent @event)
    {
        if (DictationStateMachine.Transition(_state, @event) is not { } next)
        {
            Log.EventIgnored(_log, @event, _state);
            return false;
        }
        // The change notification can precede stop by an entire device
        // drain. A crash in that gap must leave a manual-only recording.
        if (@event is Cancel && _session is { } session)
        {
            var code = session.InSecureField ? SessionMetaFile.DiscardedCode : "cancel_pending";
            if (!WriteMeta(session with { Meta = session.Meta with { Status = SessionStatus.Cancelled, ErrorCode = code } }))
            {
                SetRecoveryPermit(session, false);
            }
        }
        var ended = HotkeySessionSync.ShouldEndGrammarSession(_state, next, next);
        HotkeySession = new HotkeySession(HotkeySessionSync.EscCancels(next) ? _externalPress : null,
            ended && _capturePress.HasValue ? _capturePress : HotkeySession.EndedPress);
        if (ended)
        {
            _capturePress = null;
        }
        _state = next;
        Log.StateChanged(_log, next);
        RaiseChanged();
        return true;
    }

    private void UpdateMeta(Func<SessionMeta, SessionMeta> mutate)
    {
        if (_session is not { } session)
        {
            return;
        }
        _session = session with { Meta = mutate(session.Meta) };
        PersistMeta(_session);
    }

    private void PersistMeta(ActiveSession session)
    {
        WriteMeta(session);
        Raise(SessionUpdated, new SessionUpdatedEventArgs(session.Meta, session.Folder));
    }

    private void SetRecoveryPermit(ActiveSession session, bool permitted)
    {
        try
        {
            SessionMetaFile.SetRecoveryPermit(session.Folder, permitted);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            Log.MetaWriteFailed(_log, session.Id, e);
        }
    }

    private bool WriteMeta(ActiveSession session)
    {
        try
        {
            SessionMetaFile.Write(session.Meta, session.Folder);
            return true;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // The audio is the asset and is written separately; History still
            // gets the update in memory.
            Log.MetaWriteFailed(_log, session.Id, e);
            return false;
        }
    }

    private void SetCoachingHint(string? hint)
    {
        _coachingHint = hint;
        RaiseChanged();
    }

    private void RaiseChanged() => Raise(Changed);

    private void Raise(EventHandler? handlers)
    {
        if (handlers is null)
        {
            return;
        }
        foreach (var handler in handlers.GetInvocationList())
        {
            Notify(() => ((EventHandler)handler)(this, EventArgs.Empty));
        }
    }

    private void Raise<T>(EventHandler<T>? handlers, T args)
    {
        if (handlers is null)
        {
            return;
        }
        foreach (var handler in handlers.GetInvocationList())
        {
            Notify(() => ((EventHandler<T>)handler)(this, args));
        }
    }

    /// <summary>
    /// Runs one subscriber. Events are raised in the middle of a session's
    /// steps, so a subscriber that throws (a Credential Manager read, a History
    /// write, the pill's layout) would abort the step half-way: the state moved
    /// on, the rest never ran, and the coordinator refused every later press
    /// until a restart. The subscriber's failure is logged and the step finishes.
    /// </summary>
    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "A fault boundary: an observer's bug must never leave a session without a terminal state.")]
    private void Notify(Action handler)
    {
        try
        {
            handler();
        }
        catch (Exception e)
        {
            Log.ObserverFailed(_log, e);
        }
    }

    [Conditional("DEBUG")]
    private void AssertOnOwner() =>
        Debug.Assert(SynchronizationContext.Current == _owner, "DictationCoordinator must be used on its owning context.");

    /// <summary>One session's identity and evidence; immutable so a snapshot taken at Esc stays what it was.</summary>
    private sealed record ActiveSession(
        Guid Id,
        string Folder,
        DateTimeOffset StartedAt,
        DictationContext Context,
        SessionMeta Meta)
    {
        /// <summary>Peak level from capture: silence versus dropped-transcript evidence.</summary>
        public float PeakLevel { get; init; } = 1.0f;

        /// <summary>False when nothing measured the loudness; the peak is then a placeholder.</summary>
        public bool PeakIsTrustworthy { get; init; } = true;

        /// <summary>The clip measurably rose above the room (false when the room was never measured).</summary>
        public bool RoseAboveRoom { get; init; }

        /// <summary>Focus was in a password field: the session is discarded entirely.</summary>
        public bool InSecureField { get; init; }
    }

    private static partial class Log
    {
        [LoggerMessage(Level = LogLevel.Information, Message = "Terminating: finalizing the active dictation")]
        public static partial void TerminatingMidSession(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information, Message = "The PC locked or is going to sleep: finalizing the active dictation")]
        public static partial void LockedMidSession(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information, Message = "{What} ignored: a session is in flight")]
        public static partial void IgnoredInFlight(ILogger logger, string what);

        [LoggerMessage(Level = LogLevel.Error, Message = "A coordinator observer failed; the session carries on")]
        public static partial void ObserverFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Error, Message = "Recording the insertion outcome failed; the session still ends")]
        public static partial void OutcomeWriteFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Information, Message = "Begin ignored: session already active ({State})")]
        public static partial void BeginIgnoredActive(ILogger logger, DictationState state);

        [LoggerMessage(Level = LogLevel.Warning, Message = "Focus is in a password field: session cancelled and discarded")]
        public static partial void SecureFieldRefused(ILogger logger);

        [LoggerMessage(Level = LogLevel.Warning, Message = "The password-field check failed; insertion will check again")]
        public static partial void SecureFieldProbeFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Information, Message = "Begin refused: a secure field has focus")]
        public static partial void BeginRefused(ILogger logger);

        [LoggerMessage(Level = LogLevel.Error, Message = "Cannot start dictation with the current settings")]
        public static partial void SelectionFailed(ILogger logger);

        [LoggerMessage(Level = LogLevel.Error, Message = "Session folder could not be created")]
        public static partial void SessionFolderFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Information, Message = "Input device changed: {Message}")]
        public static partial void DeviceChanged(ILogger logger, string message);

        [LoggerMessage(Level = LogLevel.Warning, Message = "Screen vocabulary could not be read")]
        public static partial void ScreenTermsFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Information, Message = "Engine start skipped: the session moved on before the mic came up")]
        public static partial void EngineStartSkipped(ILogger logger);

        [LoggerMessage(Level = LogLevel.Error, Message = "Audio engine failed to start")]
        public static partial void EngineStartFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Warning, Message = "Failed audio engine could not be released")]
        public static partial void EngineReleaseFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Error, Message = "Audio engine failed while stopping; judging the session by the file on disk")]
        public static partial void EngineStopFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Information, Message = "Recording cap reached: finalizing")]
        public static partial void RecordingCapReached(ILogger logger);

        [LoggerMessage(Level = LogLevel.Error, Message = "Sustained audio write failures: finalizing with what was captured (F22)")]
        public static partial void WriteFailure(ILogger logger);

        [LoggerMessage(Level = LogLevel.Error, Message = "Audio engine died mid-recording ({Message}): finalizing with what was captured")]
        public static partial void EngineDied(ILogger logger, string message);

        [LoggerMessage(Level = LogLevel.Information, Message = "Carried capture {Milliseconds:F0} ms past key-up: still talking")]
        public static partial void CarriedCapture(ILogger logger, double milliseconds);

        [LoggerMessage(Level = LogLevel.Information, Message = "Finalize completion dropped: its session already ended")]
        public static partial void FinalizeCompletionDropped(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information, Message = "Room {Floor:F1} dBFS, speech {Peak:F1} dBFS, separation {Snr:F1} dB (judged against the room: {NoiseHandling})")]
        public static partial void RoomMeasured(ILogger logger, double floor, double peak, double snr, bool noiseHandling);

        [LoggerMessage(Level = LogLevel.Information, Message = "Nothing rose above the room — not sending it")]
        public static partial void NothingRoseAboveRoom(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information, Message = "Peak unmeasured: uploading rather than guessing silence")]
        public static partial void PeakUnmeasured(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information, Message = "Terminating: recording saved; it is transcribed at next launch")]
        public static partial void SavedForNextLaunch(ILogger logger);

        [LoggerMessage(Level = LogLevel.Error, Message = "Insertion failed unexpectedly; treating it as a clipboard fallback")]
        public static partial void InsertionFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Error, Message = "Transcription failed with an unexpected error")]
        public static partial void UnexpectedTranscriptionError(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Information, Message = "Empty transcript only {Snr:F1} dB above the room: no speech, not a failure")]
        public static partial void EmptyTranscriptInNoise(ILogger logger, double snr);

        [LoggerMessage(Level = LogLevel.Error, Message = "A session teardown failed")]
        public static partial void TeardownFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Error, Message = "The recording-limit timer failed")]
        public static partial void CapTimerFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Warning, Message = "Session folder could not be deleted")]
        public static partial void DiscardFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Debug, Message = "Ignored event {Event} in {State}")]
        public static partial void EventIgnored(ILogger logger, DictationEvent @event, DictationState state);

        [LoggerMessage(Level = LogLevel.Information, Message = "State → {State}")]
        public static partial void StateChanged(ILogger logger, DictationState state);

        [LoggerMessage(Level = LogLevel.Error, Message = "meta.json write failed for {SessionId}")]
        public static partial void MetaWriteFailed(ILogger logger, Guid sessionId, Exception exception);
    }
}

/// <summary>A session's meta.json was written; <see cref="Folder"/> is its session folder.</summary>
public sealed class SessionUpdatedEventArgs(SessionMeta meta, string folder) : EventArgs
{
    /// <summary>The session's metadata as written.</summary>
    public SessionMeta Meta { get; } = meta;

    /// <summary>The session's folder.</summary>
    public string Folder { get; } = folder;
}

/// <summary>A session's files were deleted entirely.</summary>
public sealed class SessionDiscardedEventArgs(Guid sessionId) : EventArgs
{
    /// <summary>The discarded session.</summary>
    public Guid SessionId { get; } = sessionId;
}
