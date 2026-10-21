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
    /// Online needs internet access, not just a link: a captive portal or a LAN
    /// with no route out would send every dictation to time out instead of to
    /// the queue.
    /// </summary>
    private static NetworkStatus Read()
    {
        try
        {
            var level = NetworkInformation.GetInternetConnectionProfile()?.GetNetworkConnectivityLevel();
            return level == NetworkConnectivityLevel.InternetAccess ? NetworkStatus.Online : NetworkStatus.Offline;
        }
        catch (Exception e) when (e is InvalidOperationException or System.Runtime.InteropServices.COMException)
        {
            return NetworkStatus.Unknown;
        }
    }
}
