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

# Finding the build tools, for the other scripts here to dot-source. Nothing is
# taken from PATH on trust: a tool just installed is not on this terminal's PATH
# yet, and the cmake that is there may be another program's, too old for the
# Visual Studio beside it.

# What an installer added since this terminal was opened.
function Update-SessionPath {
    foreach ($scope in 'Machine', 'User') {
        $added = [Environment]::GetEnvironmentVariable('Path', $scope)
        if ($added) { $env:Path = "$env:Path;$added" }
    }
}

function Test-Command { param([string] $Name) [bool](Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue) }

$VsWhere = Join-Path "${env:ProgramFiles(x86)}" 'Microsoft Visual Studio/Installer/vswhere.exe'

# The newest Visual Studio with the C++ compiler for $Arch, or null: Path and Major.
function Find-VisualStudio {
    param([string] $Arch)
    if (-not (Test-Path $VsWhere)) { return $null }
    $tools = if ($Arch -eq 'arm64') { 'Microsoft.VisualStudio.Component.VC.Tools.ARM64' } else { 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64' }
    $found = & $VsWhere -latest -products * -requires $tools -format json | Out-String | ConvertFrom-Json
    $found = @($found) | Where-Object { $_ } | Select-Object -First 1
    if (-not $found) { return $null }
    [pscustomobject]@{ Path = $found.installationPath; Major = [int]($found.installationVersion.Split('.')[0]) }
}

# Every cmake on this PC, Visual Studio's own first.
function Get-CMakeCandidate {
    param($VisualStudio)
    if ($VisualStudio) { Join-Path $VisualStudio.Path 'Common7/IDE/CommonExtensions/Microsoft/CMake/CMake/bin/cmake.exe' }
    Get-Command cmake -All -CommandType Application -ErrorAction SilentlyContinue | ForEach-Object { $_.Source }
    Join-Path "$env:ProgramFiles" 'CMake/bin/cmake.exe'
}

# A cmake that can drive this Visual Studio, and what it calls it; or null.
# "Visual Studio 18 2026" needs CMake 4.2 (its release notes, read 2026-11-23),
# and an older cmake given no generator takes another compiler or none, so the
# one it lists in `cmake --help` is named to it.
function Find-CMake {
    param($VisualStudio)
    foreach ($cmake in Get-CMakeCandidate $VisualStudio | Select-Object -Unique) {
        if (-not (Test-Path $cmake)) { continue }
        $name = [regex]::Match((& $cmake --help | Out-String), "Visual Studio $($VisualStudio.Major) \d{4}").Value
        if ($name) { return [pscustomobject]@{ Path = $cmake; Generator = $name } }
    }
    return $null
}

# The newest Vulkan SDK the engine can be built with, or null. It needs glslc
# and SPIRV-Headers' CMake package (find_package(SPIRV-Headers CONFIG REQUIRED)
# in ggml-vulkan), which an older SDK left on the PC does not have.
function Find-VulkanSdk {
    $candidates = @(
        $env:VULKAN_SDK
        [Environment]::GetEnvironmentVariable('VULKAN_SDK', 'Machine')
        [Environment]::GetEnvironmentVariable('VULKAN_SDK', 'User')
        Get-ChildItem "$env:SystemDrive/VulkanSDK" -Directory -ErrorAction SilentlyContinue |
            Sort-Object { $version = $null; if ([version]::TryParse($_.Name, [ref] $version)) { $version } else { [version] '0.0' } } -Descending |
            ForEach-Object { $_.FullName }
    )
    foreach ($sdk in $candidates | Where-Object { $_ } | Select-Object -Unique) {
        if (-not (Test-Path (Join-Path $sdk 'Bin/glslc.exe'))) { continue }
        # Either name CMake accepts: SPIRV-HeadersConfig or spirv-headers-config.
        $package = Get-ChildItem $sdk -Recurse -Filter 'SPIRV-Headers*Config.cmake' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($package) { return $sdk }
    }
    return $null
}

# Whether a Windows SDK is installed; the compiler cannot link without one.
function Test-WindowsSdk {
    [bool](Get-ChildItem (Join-Path "${env:ProgramFiles(x86)}" 'Windows Kits/10/Include/*/um/windows.h') -ErrorAction SilentlyContinue)
}

# Inno Setup 6's command-line compiler (ISCC.exe), or null.
function Find-InnoSetup {
    $candidates = @(
        (Get-Command iscc -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source)
        (Join-Path "${env:ProgramFiles(x86)}" 'Inno Setup 6/ISCC.exe')
        (Join-Path "$env:ProgramFiles" 'Inno Setup 6/ISCC.exe')
        (Join-Path "$env:LOCALAPPDATA" 'Programs/Inno Setup 6/ISCC.exe')
    )
    foreach ($iscc in $candidates | Where-Object { $_ } | Select-Object -Unique) {
        if (Test-Path $iscc) { return $iscc }
    }
    return $null
}

# The newest Windows SDK signtool.exe for this host, or null.
function Find-SignTool {
    $fromPath = Get-Command signtool -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source
    if ($fromPath) { return $fromPath }
    $archDir = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }
    $kitRoot = Join-Path "${env:ProgramFiles(x86)}" 'Windows Kits/10/bin'
    if (-not (Test-Path $kitRoot)) { return $null }
    Get-ChildItem $kitRoot -Directory -ErrorAction SilentlyContinue |
        Sort-Object { $v = $null; if ([version]::TryParse($_.Name, [ref] $v)) { $v } else { [version] '0.0' } } -Descending |
        ForEach-Object { Join-Path $_.FullName "$archDir/signtool.exe" } |
        Where-Object { Test-Path $_ } |
        Select-Object -First 1
}
