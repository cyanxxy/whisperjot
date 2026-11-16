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

using global::Windows.Networking.Connectivity;
using WhisperJot.Core.Network;

namespace WhisperJot.Platform.Windows;

/// <summary>Connectivity as Windows reports it (the network icon's own source).</summary>
public sealed class NetworkReachability : INetworkReachability, IDisposable
{
    private int _status = (int)NetworkStatus.Unknown;

    /// <summary>Starts listening for changes.</summary>
    public NetworkReachability()
    {
        NetworkInformation.NetworkStatusChanged += OnChanged;
        _status = (int)Read();
    }

    /// <inheritdoc/>
    public NetworkStatus Status => (NetworkStatus)Volatile.Read(ref _status);

    /// <inheritdoc/>
    public event EventHandler<NetworkStatusChangedEventArgs>? StatusChanged;

    /// <summary>Stops listening.</summary>
    public void Dispose() => NetworkInformation.NetworkStatusChanged -= OnChanged;

    private void OnChanged(object sender)
    {
        var status = Read();
        if (Interlocked.Exchange(ref _status, (int)status) != (int)status)
        {
            StatusChanged?.Invoke(this, new NetworkStatusChangedEventArgs(status));
        }
    }

    /// <summary>
    /// Offline only when Windows sees no link at all. Its finer levels are a
    /// hint: "the network status reported by Windows APIs is only a hint …
    /// apps should attempt to connect to their services whenever LocalAccess or
    /// higher connectivity is reported" (NetworkConnectivityLevel remarks,
    /// learn.microsoft.com, checked 2026-11-16). Behind a VPN, a proxy or a
    /// firewall that blocks Windows' own probe it stays at local access for
    /// good, and treating that as offline parked dictations and never drained
    /// them. A captive portal still fails fast and is retried like any network error.
    /// </summary>
    private static NetworkStatus Read()
    {
        try
        {
            var level = NetworkInformation.GetInternetConnectionProfile()?.GetNetworkConnectivityLevel();
            return level switch
            {
                NetworkConnectivityLevel.InternetAccess => NetworkStatus.Online,
                NetworkConnectivityLevel.LocalAccess or NetworkConnectivityLevel.ConstrainedInternetAccess => NetworkStatus.Unknown,
                _ => NetworkStatus.Offline,
            };
        }
        catch (Exception e) when (e is InvalidOperationException or System.Runtime.InteropServices.COMException)
        {
            return NetworkStatus.Unknown;
        }
    }
}
