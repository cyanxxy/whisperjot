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

namespace WhisperJot.Core.History;

/// <summary>
/// Re-sends the rows that were waiting for a service once the user has settled
/// on it again. Rows made for another one stay (<see cref="SessionMeta.MayGoTo(TranscriptionProvider)"/>).
/// </summary>
/// <remarks>
/// Never at once: the service list is a WinUI RadioButtons, whose selection
/// follows keyboard focus ("Selection follows focus", the radio button guide,
/// read 2026-11-23). Arrowing from Gemini to Parakeet chooses every service in
/// between, and a drain at each step would upload recordings to companies the
/// user only passed over.
/// </remarks>
public sealed class ServiceSwitchDrain : IDisposable
{
    /// <summary>How long a service must stay chosen. Nothing waits on it: the rows have been parked already.</summary>
    public static readonly TimeSpan Settle = TimeSpan.FromSeconds(10);

    private readonly Func<TranscriptionProvider> _chosen;
    private readonly Func<TranscriptionProvider, bool> _serviceReady;
    private readonly Action<DrainTrigger> _requestDrain;
    private readonly ITimer _timer;

    /// <summary>The service the last drain was decided for, as its enum value.</summary>
    private int _settled;

    /// <summary>Starts from the service chosen now.</summary>
    /// <param name="chosen">The chosen service, read again when the wait is over.</param>
    /// <param name="serviceReady">
    /// Whether a service has its key, or its model on this PC. Draining into one
    /// that has not would only relabel the rows.
    /// </param>
    /// <param name="requestDrain">Starts a drain; it must not block.</param>
    /// <param name="time">The clock.</param>
    public ServiceSwitchDrain(
        Func<TranscriptionProvider> chosen,
        Func<TranscriptionProvider, bool> serviceReady,
        Action<DrainTrigger> requestDrain,
        TimeProvider time)
    {
        ArgumentNullException.ThrowIfNull(chosen);
        ArgumentNullException.ThrowIfNull(time);
        _chosen = chosen;
        _serviceReady = serviceReady;
        _requestDrain = requestDrain;
        _settled = (int)chosen();
        _timer = time.CreateTimer(_ => OnSettled(), null, Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
    }

    /// <summary>Another service was chosen: the wait starts over.</summary>
    public void ServiceChanged() => _timer.Change(Settle, Timeout.InfiniteTimeSpan);

    // A round trip normally needs no work. A missed row for the last
    // settled service makes returning to it a real change.
    internal void Skipped(string? provider)
    {
        if (TranscriptionProviderInfo.TryParse(provider, out var skipped))
        {
            Interlocked.CompareExchange(ref _settled, -1, (int)skipped);
        }
    }

    /// <inheritdoc />
    public void Dispose() => _timer.Dispose();

    private void OnSettled()
    {
        var chosen = _chosen();
        if (Interlocked.Exchange(ref _settled, (int)chosen) != (int)chosen && _serviceReady(chosen))
        {
            _requestDrain(DrainTrigger.TranscriptionConfigChanged);
        }
    }
}
