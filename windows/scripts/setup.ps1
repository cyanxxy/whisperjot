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
10 SDK, CMake, the Visual Studio C++ build tools, and on x64 the Vulkan SDK the
engine's GPU support is built with (on Arm64, LLVM and Ninja instead). Windows
asks before each installer that needs it. Open a new terminal afterwards.
#>
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$arm = $env:PROCESSOR_ARCHITECTURE -eq 'ARM64'

function Install-Package {
    param([string] $Id, [string] $What, [string[]] $Options = @())
    Write-Host "==> installing $What"
    winget install --id $Id --exact --accept-source-agreements --accept-package-agreements @Options
    if ($LASTEXITCODE -ne 0) { throw "winget could not install $What (exit $LASTEXITCODE)" }
}

function Test-Command { param([string] $Name) [bool](Get-Command $Name -ErrorAction SilentlyContinue) }

if (-not (Test-Command winget)) { throw 'winget not found: install "App Installer" from the Microsoft Store first.' }

if (-not (Test-Command dotnet) -or -not (dotnet --list-sdks | Where-Object { $_ -like '10.*' })) {
    Install-Package Microsoft.DotNet.SDK.10 'the .NET 10 SDK'
}
if (-not (Test-Command git)) { Install-Package Git.Git 'Git' }
if (-not (Test-Command cmake)) { Install-Package Kitware.CMake 'CMake' }

$tools = if ($arm) { 'Microsoft.VisualStudio.Component.VC.Tools.ARM64' } else { 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64' }
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
$vs = if (Test-Path $vswhere) { & $vswhere -latest -products * -requires $tools -property installationPath } else { $null }
if (-not $vs) {
    Install-Package Microsoft.VisualStudio.2022.BuildTools 'the Visual Studio C++ build tools' @(
        '--override', "--wait --passive --add Microsoft.VisualStudio.Workload.VCTools --add $tools --includeRecommended")
}

if ($arm) {
    if (-not (Test-Path "$env:ProgramFiles/LLVM/bin/clang-cl.exe") -and -not (Test-Command clang-cl)) { Install-Package LLVM.LLVM 'LLVM' }
    if (-not (Test-Command ninja)) { Install-Package Ninja-build.Ninja 'Ninja' }
} elseif (-not [Environment]::GetEnvironmentVariable('VULKAN_SDK', 'Machine') -and -not $env:VULKAN_SDK) {
    Install-Package KhronosGroup.VulkanSDK 'the Vulkan SDK'
}

Write-Host 'Ready. Open a new terminal, then run ./scripts/build.ps1'
