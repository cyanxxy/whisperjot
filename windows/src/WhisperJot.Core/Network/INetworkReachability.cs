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

namespace WhisperJot.Core.Network;

/// <summary>What the OS says about the network path.</summary>
public enum NetworkStatus
{
    /// <summary>
    /// No report yet, or a link the OS cannot vouch for (local access only).
    /// Treated as online: guessing offline turns a row's real failure into
    /// "waiting for network", guessing online costs one attempt.
    /// </summary>
    Unknown,
    /// <summary>A usable path exists.</summary>
    Online,
    /// <summary>No path at all.</summary>
    Offline,
}

/// <summary>The OS's view of connectivity (NetworkInformation on Windows).</summary>
public interface INetworkReachability
{
    /// <summary>The latest status.</summary>
    NetworkStatus Status { get; }

    /// <summary>The status changed. Fires on an arbitrary thread.</summary>
    event EventHandler<NetworkStatusChangedEventArgs>? StatusChanged;
}

/// <summary>Helpers over <see cref="NetworkStatus"/>.</summary>
public static class NetworkStatusExtensions
{
    /// <summary>Whether a request is worth sending: anything but a reported outage.</summary>
    public static bool IsUsable(this NetworkStatus status) => status != NetworkStatus.Offline;
}

/// <summary>The network's reachability changed.</summary>
public sealed class NetworkStatusChangedEventArgs(NetworkStatus status) : EventArgs
{
    /// <summary>The new status.</summary>
    public NetworkStatus Status { get; } = status;
}
