# Copyright 2026 Mansour Damanpak
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

<#
.SYNOPSIS
Builds installable Windows release artifacts: an Inno Setup .exe installer, an MSIX package, or both.

.DESCRIPTION
    powershell -ExecutionPolicy Bypass -File ./scripts/release.ps1 [-Arch x64|arm64] [-Format Exe|Msix|All] [-CpuOnly] [-CertPath <pfx>] [-CertPassword <pw>] [-CertThumbprint <sha1>]

Builds the pinned on-device engine (transcribe.cpp) if needed, publishes the
WinUI 3 app as Native AOT, verifies the native runtime DLLs are present, signs
the outputs when a certificate is supplied, and writes artifacts under
windows/artifacts/release/.

For the .exe installer, Inno Setup 6 must be installed:
    winget install --id JRSoftware.InnoSetup --exact
#>
param(
    [ValidateSet('x64', 'arm64')]
    [string] $Arch = $(if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }),
    [ValidateSet('Exe', 'Msix', 'All')]
    [string] $Format = 'Exe',
    [switch] $CpuOnly,
    # Optional Authenticode signing: pass either a .pfx file (with password) or
    # a SHA-1 thumbprint of a certificate already installed in the user store.
    [string] $CertPath = '',
    [string] $CertPassword = '',
    [string] $CertThumbprint = '',
    [string] $TimestampUrl = 'http://timestamp.digicert.com'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'tools.ps1')
Update-SessionPath

$windows = Split-Path -Parent $PSScriptRoot
$appProject = Join-Path $windows 'src/WhisperJot.App'
$platform = if ($Arch -eq 'arm64') { 'ARM64' } else { 'x64' }
$rid = if ($Arch -eq 'arm64') { 'win-arm64' } else { 'win-x64' }

# Version comes from Directory.Build.props (pinned equal to macos/project.yml by AppIdentityTests).
$props = Get-Content -Raw (Join-Path $windows 'Directory.Build.props')
$versionMatch = [regex]::Match($props, '<Version>([^<]+)</Version>')
if (-not $versionMatch.Success) { throw 'Could not find <Version> in windows/Directory.Build.props.' }
$version = $versionMatch.Groups[1].Value.Trim()

# 1. Ensure the pinned on-device engine is built for this architecture.
$engine = Join-Path $windows "build/transcribe/$Arch"
$pin = [regex]::Match((Get-Content -Raw (Join-Path $PSScriptRoot 'build-transcribe.ps1')), "else \{ '([0-9a-f]{40})' \}").Groups[1].Value
$vulkan = if ($Arch -eq 'x64' -and -not $CpuOnly) { 'ON' } else { 'OFF' }
$stamp = Join-Path $engine 'built.txt'
$have = if (Test-Path $stamp) { (Get-Content -Raw $stamp).Trim() } else { '' }
if (-not $pin -or ($have -ne "$pin vulkan=$vulkan" -and $have -ne "$pin vulkan=ON")) {
    Write-Host "==> building the on-device engine ($Arch, Vulkan $vulkan)"
    & (Join-Path $PSScriptRoot 'build-transcribe.ps1') -Arch $Arch -CpuOnly:$CpuOnly
}

# Signing setup, when requested.
$wantsSigning = [bool]($CertPath -or $CertThumbprint)
$signTool = $null
if ($wantsSigning) {
    $signTool = Find-SignTool
    if (-not $signTool) { throw 'signtool.exe not found: install the Windows 10/11 SDK.' }
    if ($CertPath -and -not (Test-Path $CertPath)) { throw "Certificate file not found: $CertPath" }
}

function Invoke-CodeSign {
    param([string] $Path)
    if (-not $wantsSigning) { return }
    $signArgs = @('sign', '/fd', 'SHA256', '/tr', $TimestampUrl, '/td', 'SHA256')
    if ($CertPath) {
        $signArgs += @('/f', (Resolve-Path $CertPath).Path)
        if ($CertPassword) { $signArgs += @('/p', $CertPassword) }
    } else {
        $signArgs += @('/sha1', $CertThumbprint)
    }
    $signArgs += $Path
    & $signTool @signArgs
    if ($LASTEXITCODE -ne 0) { throw "signtool failed on $Path (exit $LASTEXITCODE)" }
}

$releaseDir = Join-Path $windows 'artifacts/release'
New-Item -ItemType Directory -Force -Path $releaseDir | Out-Null

$requiredDlls = @('transcribe.dll', 'msvcp140.dll')
if ($Arch -eq 'x64' -and -not $CpuOnly) { $requiredDlls += 'ggml-vulkan.dll' }

if ($Format -in 'Exe', 'All') {
    $iscc = Find-InnoSetup
    if (-not $iscc) {
        throw "Inno Setup 6 (ISCC.exe) not found. Install it with: winget install --id JRSoftware.InnoSetup --exact"
    }

    $publishDir = Join-Path $windows "artifacts/publish-$Arch"
    if (Test-Path $publishDir) { Remove-Item -Recurse -Force $publishDir }

    # Unpackaged + self-contained Windows App SDK + Native AOT: end users get a
    # standalone app with no separate .NET or Windows App Runtime prerequisite.
    $publishFlags = @(
        '-c', 'Release'
        '-r', $rid
        "-p:Platform=$platform"
        '-p:WindowsPackageType=None'
        '-p:WindowsAppSDKSelfContained=true'
        '-o', $publishDir
    )
    if ($CpuOnly) { $publishFlags += '-p:AllowNoVulkan=true' }

    Write-Host "==> publishing unpackaged Native AOT app ($Arch, v$version)"
    dotnet publish $appProject @publishFlags
    if ($LASTEXITCODE -ne 0) { throw "dotnet publish failed (exit $LASTEXITCODE)" }

    foreach ($dll in $requiredDlls) {
        if (-not (Test-Path (Join-Path $publishDir $dll))) {
            throw "$dll is missing from $publishDir"
        }
    }
    $appExe = Join-Path $publishDir 'WhisperJot.exe'
    if (-not (Test-Path $appExe)) { throw "WhisperJot.exe is missing from $publishDir" }

    if ($wantsSigning) {
        Write-Host "==> signing WhisperJot.exe"
        Invoke-CodeSign $appExe
    }

    $iss = Join-Path $windows 'installer/WhisperJot.iss'
    $isccArgs = @(
        "/DAppVersion=$version"
        "/DAppArch=$Arch"
        "/DSourceDir=$publishDir"
        "/DOutputDir=$releaseDir"
    )
    if ($wantsSigning) {
        # Let Inno Setup sign both the installer and the embedded uninstaller.
        # Inno Setup expands $q to a literal quote, avoiding native CLI escaping issues.
        $signCmd = "`$q$signTool`$q sign /fd SHA256 /tr $TimestampUrl /td SHA256"
        if ($CertPath) {
            $resolvedCert = (Resolve-Path $CertPath).Path
            $signCmd += " /f `$q$resolvedCert`$q"
            if ($CertPassword) { $signCmd += " /p `$q$CertPassword`$q" }
        } else {
            $signCmd += " /sha1 $CertThumbprint"
        }
        $signCmd += ' $f'
        $isccArgs += '/DEnableSignTool'
        $isccArgs += "/swhisperjot=$signCmd"
    }
    $isccArgs += $iss

    Write-Host "==> building Inno Setup installer ($Arch)"
    & $iscc @isccArgs
    if ($LASTEXITCODE -ne 0) { throw "ISCC.exe failed (exit $LASTEXITCODE)" }

    $setupExe = Join-Path $releaseDir "WhisperJot-$version-$Arch-setup.exe"
    if (-not (Test-Path $setupExe)) { throw "Expected installer not found at $setupExe" }
    # Inno Setup VersionInfoProductTextVersion defaults to AppVersion (2026-12-30).
    if ((Get-Item $setupExe).VersionInfo.ProductVersion -cne $version) {
        throw "Setup product version does not match $version."
    }
    $sizeMb = [math]::Round((Get-Item $setupExe).Length / 1MB, 1)
    Write-Host "OK: $setupExe ($sizeMb MB)"
}

if ($Format -in 'Msix', 'All') {
    $msixDir = Join-Path $windows "artifacts/msix-$Arch/"
    if (Test-Path $msixDir) { Remove-Item -Recurse -Force $msixDir }

    $msixFlags = @(
        '-c', 'Release'
        "-p:Platform=$platform"
        '-p:GenerateAppxPackageOnBuild=true'
        "-p:AppxPackageDir=$msixDir"
    )
    if ($CpuOnly) { $msixFlags += '-p:AllowNoVulkan=true' }

    Write-Host "==> building MSIX package ($Arch, v$version)"
    dotnet publish $appProject @msixFlags
    if ($LASTEXITCODE -ne 0) { throw "MSIX publish failed (exit $LASTEXITCODE)" }

    $msix = Get-ChildItem $msixDir -Recurse -Filter "*_$Arch.msix" |
        Where-Object { $_.FullName -notmatch '[\\/]Dependencies[\\/]' } |
        Select-Object -First 1
    if (-not $msix) { throw "No app MSIX was produced under $msixDir" }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::OpenRead($msix.FullName)
    try {
        # Microsoft Learn, package manifest Identity (2026-12-30). Check the
        # built four-part version before giving the package its release name.
        $manifest = [System.Xml.XmlDocument]::new()
        $stream = $zip.GetEntry('AppxManifest.xml').Open()
        try { $manifest.Load($stream) } finally { $stream.Dispose() }
        if ($manifest.Package.Identity.Version -cne "$version.0") {
            throw "MSIX identity version does not match $version.0."
        }
        $entryNames = $zip.Entries | ForEach-Object { ($_.FullName -split '/')[-1] }
        foreach ($dll in $requiredDlls) {
            if ($entryNames -notcontains $dll) { throw "$dll is missing from $($msix.Name)" }
        }
    } finally {
        $zip.Dispose()
    }

    $destMsix = Join-Path $releaseDir "WhisperJot-$version-$Arch.msix"
    Copy-Item -Force $msix.FullName $destMsix
    if ($wantsSigning) {
        Write-Host "==> signing $destMsix"
        Invoke-CodeSign $destMsix
    }
    $sizeMb = [math]::Round((Get-Item $destMsix).Length / 1MB, 1)
    Write-Host "OK: $destMsix ($sizeMb MB)"
}
