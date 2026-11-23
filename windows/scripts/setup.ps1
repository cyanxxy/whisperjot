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
Installs what a Windows PC needs to build the app: run once.

.DESCRIPTION
    powershell -ExecutionPolicy Bypass -File ./scripts/setup.ps1

Checks each tool first and installs only what is missing, with winget: the .NET
10 SDK, Git, CMake, the Visual Studio C++ build tools, and on x64 the Vulkan SDK
the engine's GPU support is built with (on Arm64, LLVM and Ninja instead).
Windows asks before each installer that needs it. Safe to run again.
#>
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'tools.ps1')
Update-SessionPath

$arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }
$restart = $false

# winget's return codes (returnCodes.md in winget-cli, read 2026-11-23). The
# first four all say it is already here, which the check after each install
# settles; the last that Windows wants a restart to finish.
$alreadyHere = -1978335189, -1978335135, -1978335153, -1978334963
$restartNeeded = -1978334967

function Install-Package {
    param([string] $Id, [string] $What, [string[]] $Options = @())
    Write-Host "==> installing $What"
    winget install --id $Id --exact --source winget --accept-source-agreements --accept-package-agreements @Options
    if ($LASTEXITCODE -eq $restartNeeded) { $script:restart = $true }
    elseif ($LASTEXITCODE -ne 0 -and $alreadyHere -notcontains $LASTEXITCODE) { throw "winget could not install $What (exit $LASTEXITCODE)" }
    Update-SessionPath
}

function Assert-Installed {
    param([bool] $Found, [string] $What)
    if (-not $Found -and -not $script:restart) { throw "$What was installed but cannot be found. Restart Windows and run this again." }
}

if (-not (Test-Command winget)) { throw 'winget not found: install "App Installer" from the Microsoft Store first.' }

# The floor global.json sets, in the same feature line or a later one.
$floor = [version][regex]::Match((Get-Content -Raw (Join-Path $PSScriptRoot '../global.json')), '"version":\s*"([\d.]+)"').Groups[1].Value
function Test-DotNet {
    if (-not (Test-Command dotnet)) { return $false }
    [bool](dotnet --list-sdks | ForEach-Object { [regex]::Match($_, '^\d+\.\d+\.\d+(?= )').Value } |
        Where-Object { $_ -and ([version] $_).Major -eq $floor.Major -and [version] $_ -ge $floor })
}
if (-not (Test-DotNet)) {
    Install-Package Microsoft.DotNet.SDK.10 'the .NET 10 SDK'
    Assert-Installed (Test-DotNet) ".NET SDK $floor or newer"
}

if (-not (Test-Command git)) {
    Install-Package Git.Git 'Git'
    Assert-Installed (Test-Command git) 'Git'
}

if (-not (Find-VisualStudio $arch)) {
    $tools = if ($arch -eq 'arm64') { 'Microsoft.VisualStudio.Component.VC.Tools.ARM64' } else { 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64' }
    $add = "--add Microsoft.VisualStudio.Workload.VCTools --add $tools --add Microsoft.VisualStudio.Component.VC.CMake.Project --includeRecommended --passive --norestart"
    $installed = if (Test-Path $VsWhere) {
        & $VsWhere -latest -products Microsoft.VisualStudio.Product.BuildTools -format json | Out-String | ConvertFrom-Json
    }
    $installed = @($installed) | Where-Object { $_ } | Select-Object -First 1
    if ($installed) {
        # Build Tools without C++: winget would only say they are installed, so
        # the installer is asked to add to them (its command-line page, read
        # 2026-11-23; it must not be started from its own folder).
        Write-Host '==> adding the C++ compiler to the Visual Studio Build Tools'
        $modify = Start-Process (Join-Path (Split-Path $VsWhere) 'setup.exe') -Verb RunAs -Wait -PassThru -WorkingDirectory $PSScriptRoot `
            -ArgumentList "modify --installPath `"$($installed.installationPath)`" --channelId $($installed.channelId) $add"
        if ($modify.ExitCode -eq 3010) { $restart = $true }
        elseif ($modify.ExitCode -ne 0) { throw "the C++ compiler was not added (exit $($modify.ExitCode))" }
    } else {
        Install-Package Microsoft.VisualStudio.2022.BuildTools 'the Visual Studio C++ build tools' @('--override', "--wait $add")
    }
    Assert-Installed ([bool](Find-VisualStudio $arch)) 'The C++ compiler'
}
if (-not (Test-WindowsSdk)) {
    Install-Package Microsoft.WindowsSDK.10.0.26100 'the Windows SDK'
    Assert-Installed (Test-WindowsSdk) 'The Windows SDK'
}

$vs = Find-VisualStudio $arch
if ($vs -and -not (Find-CMake $vs)) {
    # None, or only ones older than this Visual Studio.
    Install-Package Kitware.CMake 'CMake'
    Assert-Installed ([bool](Find-CMake $vs)) "A CMake that knows Visual Studio $($vs.Major)"
}

if ($arch -eq 'arm64') {
    if (-not (Test-Path "$env:ProgramFiles/LLVM/bin/clang-cl.exe") -and -not (Test-Command clang-cl)) { Install-Package LLVM.LLVM 'LLVM' }
    if (-not (Test-Command ninja)) { Install-Package Ninja-build.Ninja 'Ninja' }
} elseif (-not (Find-VulkanSdk)) {
    Install-Package KhronosGroup.VulkanSDK 'the Vulkan SDK'
    Assert-Installed ([bool](Find-VulkanSdk)) 'A Vulkan SDK with glslc and SPIRV-Headers'
}

if ($restart) { Write-Warning 'Restart Windows before building: an installer needs it to finish.' }
Write-Host 'Ready. Build with: powershell -ExecutionPolicy Bypass -File ./scripts/build.ps1 -Run'
