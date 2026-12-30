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

using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.Security.Credentials;
using WhisperJot.Core.Secrets;

namespace WhisperJot.Platform.Windows;

/// <summary>
/// API keys in Windows Credential Manager, the Keychain's counterpart: one
/// generic credential per account, encrypted by Windows with the user's logon
/// secret and never written anywhere else.
/// </summary>
/// <remarks>
/// Unlike a Keychain item there is no per-app access list: any process running
/// as the same user can read these. docs/PRIVACY.md says so.
/// </remarks>
public sealed class CredentialManagerSecretStore : ISecretStore
{
    /// <summary>CRED_MAX_CREDENTIAL_BLOB_SIZE: API keys are far smaller.</summary>
    private const int MaxSecretBytes = 5 * 512;

    private readonly string _service;

    /// <summary>Stores credentials under <c>{service}:{account id}</c>.</summary>
    public CredentialManagerSecretStore(string service)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(service);
        _service = service;
    }

    /// <inheritdoc/>
    public event EventHandler<SecretChangedEventArgs>? Changed;

    /// <inheritdoc/>
    public string? Read(SecretAccount account) => ReadCredential(account, includeKey: true).Key;

    // CREDENTIALW.LastWritten records the last modification by any process
    // (Microsoft Learn, 2026-12-30). An event raised after CredWrite leaves
    // a window in which a retry can read a new key under the old version.
    internal long Version(SecretAccount account)
    {
        try
        {
            return ReadCredential(account, includeKey: false).Version;
        }
        catch (Win32Exception)
        {
            // An inaccessible key is distinct from a missing one. Neither
            // authorizes dispatch if the key becomes readable mid-request.
            return long.MinValue;
        }
    }

    private unsafe (string? Key, long Version) ReadCredential(SecretAccount account, bool includeKey)
    {
        if (!PInvoke.CredRead(Target(account), CRED_TYPE.CRED_TYPE_GENERIC, out var credential))
        {
            var error = Marshal.GetLastPInvokeError();
            return error == (int)WIN32_ERROR.ERROR_NOT_FOUND
                ? (null, 0)
                : throw new Win32Exception(error, $"Reading the {account.Label()} failed.");
        }
        try
        {
            var stamp = credential->LastWritten;
            var version = ((long)stamp.dwHighDateTime << 32) | (uint)stamp.dwLowDateTime;
            return (includeKey ? Encoding.UTF8.GetString(credential->CredentialBlob, (int)credential->CredentialBlobSize) : null, version);
        }
        finally
        {
            PInvoke.CredFree(credential);
        }
    }

    /// <inheritdoc/>
    public unsafe void Save(SecretAccount account, string secret)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(secret);
        var bytes = Encoding.UTF8.GetBytes(secret.Trim());
        if (bytes.Length > MaxSecretBytes)
        {
            throw new ArgumentException("That is too long to be an API key.", nameof(secret));
        }
        var target = Target(account);
        var userName = account.StableId();
        fixed (byte* blob = bytes)
        fixed (char* targetName = target)
        fixed (char* user = userName)
        {
            var credential = new CREDENTIALW
            {
                Type = CRED_TYPE.CRED_TYPE_GENERIC,
                TargetName = targetName,
                UserName = user,
                CredentialBlob = blob,
                CredentialBlobSize = (uint)bytes.Length,
                // Per user, kept across logons on this PC; never roamed with a profile.
                Persist = CRED_PERSIST.CRED_PERSIST_LOCAL_MACHINE,
            };
            try
            {
                if (!PInvoke.CredWrite(credential, 0))
                {
                    throw new Win32Exception(Marshal.GetLastPInvokeError(), $"Saving the {account.Label()} failed.");
                }
            }
            finally
            {
                Array.Clear(bytes);
            }
        }
        Changed?.Invoke(this, new SecretChangedEventArgs(account));
    }

    /// <inheritdoc/>
    public bool Delete(SecretAccount account)
    {
        if (!PInvoke.CredDelete(Target(account), CRED_TYPE.CRED_TYPE_GENERIC))
        {
            var error = Marshal.GetLastPInvokeError();
            return error == (int)WIN32_ERROR.ERROR_NOT_FOUND
                ? false
                : throw new Win32Exception(error, $"Removing the {account.Label()} failed.");
        }
        Changed?.Invoke(this, new SecretChangedEventArgs(account));
        return true;
    }

    /// <inheritdoc/>
    public bool Has(SecretAccount account) => Read(account) is not null;

    private string Target(SecretAccount account) => $"{_service}:{account.StableId()}";
}
