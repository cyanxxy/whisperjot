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
Builds the Windows app with everything in it: the on-device engine, then the app.

.DESCRIPTION
    powershell -ExecutionPolicy Bypass -File ./scripts/build.ps1 [-Arch x64|arm64] [-Configuration Debug|Release] [-CpuOnly] [-Run]

The engine is built only when it is missing, pinned to another revision, or
without the Vulkan it should have; after that this is an ordinary build.
Run ./scripts/setup.ps1 once on a new PC.
#>
param(
    [ValidateSet('x64', 'arm64')]
    [string] $Arch = $(if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }),
    [ValidateSet('Debug', 'Release')]
    [string] $Configuration = 'Release',
    [switch] $CpuOnly,
    # Start the app once it is built.
    [switch] $Run
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'tools.ps1')
Update-SessionPath

$windows = Split-Path -Parent $PSScriptRoot
$engine = Join-Path $windows "build/transcribe/$Arch"
$pin = [regex]::Match((Get-Content -Raw (Join-Path $PSScriptRoot 'build-transcribe.ps1')), "else \{ '([0-9a-f]{40})' \}").Groups[1].Value
$vulkan = if ($Arch -eq 'x64' -and -not $CpuOnly) { 'ON' } else { 'OFF' }
$stamp = Join-Path $engine 'built.txt'
$have = if (Test-Path $stamp) { (Get-Content -Raw $stamp).Trim() } else { '' }
# A build with Vulkan also serves a request without it.
if (-not $pin -or ($have -ne "$pin vulkan=$vulkan" -and $have -ne "$pin vulkan=ON")) {
    Write-Host "==> the on-device engine ($Arch, Vulkan $vulkan)"
    & (Join-Path $PSScriptRoot 'build-transcribe.ps1') -Arch $Arch -CpuOnly:$CpuOnly
}

$platform = if ($Arch -eq 'arm64') { 'ARM64' } else { 'x64' }
$app = Join-Path $windows 'src/WhisperJot.App'
$flags = @("-p:Platform=$platform", '-p:WindowsPackageType=None')
if ($CpuOnly) { $flags += '-p:AllowNoVulkan=true' }
Write-Host "==> the app ($platform, $Configuration)"
dotnet build $app -c $Configuration @flags
if ($LASTEXITCODE -ne 0) { throw "the app did not build (exit $LASTEXITCODE)" }
if ($Run) { dotnet run --project $app -c $Configuration --no-build @flags }
