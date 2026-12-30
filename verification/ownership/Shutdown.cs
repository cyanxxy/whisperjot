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

// Compile the tray message decisions and bounded loop with an inert
// dispatcher. A tick represents a second of owner work, never wall time.
internal sealed class Shutdown
{
    private static class PInvoke
    {
        internal const uint WM_QUERYENDSESSION = 0x11, WM_ENDSESSION = 0x16, WM_CLOSE = 0x10;
        internal static void ShutdownBlockReasonCreate(int window, string reason) { }
    }
    private readonly record struct LRESULT(int Value);
    private readonly record struct WPARAM(int Value);
    private sealed class Clock
    {
        internal long Now;
        internal long GetTimestamp() => Now;
        internal TimeSpan GetElapsedTime(long start) => TimeSpan.FromSeconds(Now - start);
    }

    private readonly Clock _time = new();
    private const int _window = 1;
    private readonly TimeSpan _quitDeadline = TimeSpan.FromSeconds(5);
    private bool _ending, _disposed;
    private int _requests, _pumps;
    private int _finishAt;
    private void _quit() => _requests++;
    private bool PumpOne(TimeSpan remaining)
    {
        if (++_pumps > 5 || remaining != TimeSpan.FromSeconds(6 - _pumps))
        {
            throw new InvalidOperationException("shutdown deadline reset");
        }
        _time.Now++;
        _disposed = _pumps == _finishAt;
        if (_pumps == 1) { Send(PInvoke.WM_ENDSESSION, 1); }
        return true;
    }

    private LRESULT Send(uint message, int value)
    {
        var tray = this;
        var wParam = new WPARAM(value);
        /* messages */
        throw new InvalidOperationException("unhandled message");
    }

    /* end session */

    internal static void Check()
    {
        foreach (int finish in new[] { 1, 3, 5, 6 })
        {
            var tray = new Shutdown { _finishAt = finish };
            if (tray.Send(PInvoke.WM_QUERYENDSESSION, 0).Value != 1
                || tray.Send(PInvoke.WM_ENDSESSION, 0).Value != 0 || tray._requests != 0 || tray._ending)
            {
                throw new InvalidOperationException("shutdown veto or cancelled shutdown");
            }
            if (tray.Send(PInvoke.WM_ENDSESSION, 1).Value != 0 || tray._requests != 1
                || tray._pumps != Math.Min(finish, 5))
            {
                throw new InvalidOperationException("missed, repeated, or unbounded termination");
            }
        }
        var close = new Shutdown();
        if (close.Send(PInvoke.WM_CLOSE, 0).Value != 0 || close._requests != 1 || close._pumps != 0)
        {
            throw new InvalidOperationException("WM_CLOSE did not use orderly quit");
        }
        Console.WriteLine("PASS session query, cancellation, confirmation, nested delivery, deadline and close");
    }
}
