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
Builds transcribe.cpp for Windows: the on-device runtime Parakeet runs on.

.DESCRIPTION
    ./scripts/build-transcribe.ps1 [-Arch x64|arm64] [-Source <path-to-transcribe.cpp>] [-CpuOnly]

With no -Source it fetches the pinned revision into build/transcribe.cpp. The
DLLs land in build/transcribe/<arch>/ (gitignored), where
WhisperJot.Platform.Windows picks them up and copies them beside the app and
the headless harness. The app project refuses to build without them
(-p:AllowNoLocalEngine=true skips that), because an app without them looks the
same and quietly has no on-device models. ./scripts/build.ps1 runs this first.

Why it is built here: transcribe.cpp published no Windows release asset when
this was written. 0.4.2 attaches one for x64 with Vulkan and none for Arm64
(releases page, read 2026-11-25), and nobody has checked that it has the shape
below.

The shape, and why:

  * Shared, with backends as loadable modules (TRANSCRIBE_GGML_BACKEND_DL).
    transcribe.dll loads ggml-vulkan.dll and the CPU modules from its own
    folder at first use. On a PC without a Vulkan driver the Vulkan module
    fails to load and is skipped while the CPU keeps working - the
    library's documented shape for Windows, and what lets the app tell the
    library never to open the Vulkan module after a GPU crash.
  * clang-cl on Arm64. ggml refuses MSVC for Arm unless it tunes for the
    build machine (GGML_NATIVE, which a module build forbids), and a binary
    tuned for the CI runner's CPU could crash on a Snapdragon. So Arm64
    builds with clang-cl and Ninja inside a Visual Studio developer shell,
    targeting baseline Armv8 - the same compiler llama.cpp ships Windows on
    Arm with. It needs LLVM (winget install LLVM.LLVM) and Ninja.
  * Vulkan on x64, CPU on Arm64, as Hex ships them (anomalyco/hex,
    .github/workflows/check-windows.yml, read 2026-11-15). Vulkan needs the
    LunarG SDK, and an x64 build without it stops: a CPU-only engine is several
    times slower and looks the same. -CpuOnly asks for one on purpose.
  * Every x64 CPU variant (GGML_CPU_ALL_VARIANTS): ggml picks the best one
    for the CPU it finds at run time, so one build is fast on a new CPU and
    does not crash with an illegal instruction on an old one.
  * Visual Studio and CMake are chosen together and named to each other
    (tools.ps1), so neither CMAKE_GENERATOR, an old cmake on PATH nor a second
    Visual Studio decides what compiles the engine.
  * Compiled in %LOCALAPPDATA%\wjt, not under this folder: MSBuild stops at
    260 characters and the Vulkan shader generator is a project nested inside
    the build. transcribe.cpp shortens its Cargo build the same way
    (%LOCALAPPDATA%\tcs, .github/workflows/rust-ci.yml). What an earlier run
    left there is reused only if everything it was configured with is the same:
    CMake refuses, or worse mixes, a cache made with another generator or SDK.
  * The Visual C++ runtime is copied beside the DLLs (Microsoft's "local
    deployment"). A static runtime would give each of the five DLLs its own
    copy of the C++ heap across a C ABI that hands memory between them; the
    shared one would otherwise need the VC++ Redistributable installed.
#>
param(
    [ValidateSet('x64', 'arm64')]
    [string] $Arch = $(if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }),
    [string] $Source,
    # An engine with no GPU support, for a PC that cannot install the Vulkan SDK.
    [switch] $CpuOnly
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# The revision the C# binding (GgufTranscribeNative.cs) is declared against:
# transcribe.cpp 0.4.2, the same commit the macOS build pins. Moving it is
# deliberate: re-read include/transcribe.h and the binding's AbiMismatch
# check reports any struct that no longer lines up.
$Revision = if ($env:TRANSCRIBE_REVISION) { $env:TRANSCRIBE_REVISION } else { '275cd50d2c4104c204009a197ac091b9687668e5' }
$Repository = if ($env:TRANSCRIBE_REPO) { $env:TRANSCRIBE_REPO } else { 'https://github.com/handy-computer/transcribe.cpp' }

$windows = Split-Path -Parent $PSScriptRoot
$buildRoot = Join-Path $windows 'build'
$src = if ($Source) { $Source } else { Join-Path $buildRoot 'transcribe.cpp' }
$obj = Join-Path "$env:LOCALAPPDATA" "wjt/$Arch"
$stage = Join-Path $buildRoot "transcribe-stage/$Arch"
$out = Join-Path $buildRoot "transcribe/$Arch"

function Invoke-Checked {
    param([string] $What, [scriptblock] $Command)
    & $Command
    if ($LASTEXITCODE -ne 0) { throw "$What failed (exit $LASTEXITCODE)" }
}

# The commit checked out in $src, or nothing. Windows PowerShell makes an error
# of anything git writes to a redirected stderr, and a fetch that was cut short
# leaves a repository with no commit to name.
function Get-Revision {
    $ErrorActionPreference = 'Continue'
    git -C $src rev-parse -q --verify HEAD 2>$null
}

. (Join-Path $PSScriptRoot 'tools.ps1')
Update-SessionPath

if (-not (Test-Command git)) { throw 'git not found. Run ./scripts/setup.ps1.' }
$vs = Find-VisualStudio $Arch
if (-not $vs) { throw "no Visual Studio with the C++ tools for $Arch found. Run ./scripts/setup.ps1." }
$cmake = Find-CMake $vs
if (-not $cmake) { throw "no CMake that knows Visual Studio $($vs.Major) found. Run ./scripts/setup.ps1." }
Write-Host "==> $($cmake.Generator) at $($vs.Path)"
Write-Host "==> $($cmake.Path)"

if (-not $Source -and (Test-Path $src) -and (Get-Revision) -ne $Revision) {
    # An older pin, or a fetch cut short; only a checkout made here is replaced.
    Remove-Item -Recurse -Force $src
}
if (-not (Test-Path $src)) {
    Write-Host "==> fetching transcribe.cpp @ $Revision"
    New-Item -ItemType Directory -Force -Path $src | Out-Null
    # Fetched by revision rather than cloned by branch, so a bare commit works.
    Invoke-Checked 'git init' { git init -q $src }
    Invoke-Checked 'git remote add' { git -C $src remote add origin $Repository }
    git -C $src fetch --depth 1 -q origin $Revision
    if ($LASTEXITCODE -ne 0) {
        Write-Host '==> the server would not serve that revision directly; fetching the branch'
        Invoke-Checked 'git fetch' { git -C $src fetch -q origin }
    }
    Invoke-Checked 'git checkout' { git -C $src -c advice.detachedHead=false checkout -q --detach $Revision }
}
$built = Get-Revision
Write-Host "==> source: $src @ $built"
if ($built -ne $Revision) {
    # Not fatal: a working copy may be passed in deliberately. Said out loud,
    # because the binding is declared against one specific header.
    Write-Warning "this is not the pinned revision ($Revision)"
}

$vulkan = 'OFF'
if ($Arch -eq 'x64') {
    if ($CpuOnly) {
        Write-Warning 'Building a CPU-only engine, as asked.'
    } else {
        $sdk = Find-VulkanSdk
        if (-not $sdk) {
            throw 'No Vulkan SDK with glslc and SPIRV-Headers was found (an older SDK has no SPIRV-Headers), and models need it to run on the GPU. Run ./scripts/setup.ps1, or pass -CpuOnly.'
        }
        # What CMake's FindVulkan and ggml-vulkan read.
        $env:VULKAN_SDK = $sdk
        Write-Host "==> $sdk"
        $vulkan = 'ON'
    }
}

if ($Arch -eq 'arm64') {
    $hostArch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'amd64' }
    # The SDK headers and libraries for Arm64, for clang-cl to link against.
    & (Join-Path $vs.Path 'Common7/Tools/Launch-VsDevShell.ps1') -Arch arm64 -HostArch $hostArch -SkipAutomaticLocation | Out-Null
    $clang = Get-Command clang-cl -ErrorAction SilentlyContinue
    if (-not $clang -and (Test-Path "$env:ProgramFiles/LLVM/bin/clang-cl.exe")) { $clang = Get-Item "$env:ProgramFiles/LLVM/bin/clang-cl.exe" }
    if (-not $clang) { throw 'clang-cl not found: install LLVM (winget install LLVM.LLVM)' }
    if (-not (Get-Command ninja -ErrorAction SilentlyContinue)) { throw 'ninja not found: install it (winget install Ninja-build.Ninja)' }
    $clangPath = if ($clang -is [System.Management.Automation.CommandInfo]) { $clang.Source } else { $clang.FullName }
    $clangPath = $clangPath -replace '\\', '/'
    # The target named, not left to clang-cl's default: an x64 LLVM install
    # running under emulation would otherwise build for x64.
    $generator = @('-G', 'Ninja', '-DCMAKE_BUILD_TYPE=Release',
        "-DCMAKE_C_COMPILER=$clangPath", "-DCMAKE_CXX_COMPILER=$clangPath",
        '-DCMAKE_C_COMPILER_TARGET=aarch64-pc-windows-msvc', '-DCMAKE_CXX_COMPILER_TARGET=aarch64-pc-windows-msvc')
} else {
    # The instance named too: with two of one version, which one CMake takes is
    # undefined (CMAKE_GENERATOR_INSTANCE, read 2026-11-23).
    $generator = @('-G', $cmake.Generator, '-A', 'x64', "-DCMAKE_GENERATOR_INSTANCE=$($vs.Path -replace '\\', '/')")
}
$configure = @(
    '-S', $src, '-B', $obj) + $generator + @(
    '-DTRANSCRIBE_BUILD_SHARED=ON',
    '-DTRANSCRIBE_GGML_BACKEND_DL=ON',
    "-DTRANSCRIBE_VULKAN=$vulkan",
    '-DTRANSCRIBE_BUILD_TESTS=OFF',
    '-DTRANSCRIBE_BUILD_EXAMPLES=OFF',
    '-DTRANSCRIBE_BUILD_TOOLS=OFF',
    '-DTRANSCRIBE_INSTALL=ON',
    '-DTRANSCRIBE_USE_OPENMP=OFF',
    '-DTRANSCRIBE_USE_SYSTEM_BLAS=OFF',
    '-DGGML_OPENMP=OFF'
)
if ($Arch -eq 'x64') {
    # The flags transcribe.cpp's own Windows wheel builds with (pyproject.toml,
    # lane cpu-vulkan): every CPU tier, with the conservative floor under it.
    $configure += '-DGGML_CPU_ALL_VARIANTS=ON', '-DTRANSCRIBE_X86_CONSERVATIVE=ON'
}

$configured = Join-Path $obj 'configured.txt'
$with = (@($built, $cmake.Path, (Get-Item $cmake.Path).VersionInfo.FileVersion, $env:VULKAN_SDK) + $configure) -join "`n"
if ((Test-Path $obj) -and (-not (Test-Path $configured) -or [IO.File]::ReadAllText($configured) -ne $with)) {
    Remove-Item -Recurse -Force $obj
}
New-Item -ItemType Directory -Force -Path $obj | Out-Null

Write-Host "==> configure ($Arch, Vulkan $vulkan) in $obj"
Invoke-Checked 'cmake configure' { & $cmake.Path @configure }
# Only once it worked: what a failed configure leaves is not reused.
[IO.File]::WriteAllText($configured, $with)
Write-Host '==> build'
Invoke-Checked 'cmake build' { & $cmake.Path --build $obj --config Release --parallel }
if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
Invoke-Checked 'cmake install' { & $cmake.Path --install $obj --config Release --prefix $stage }

if (Test-Path $out) { Remove-Item -Recurse -Force $out }
New-Item -ItemType Directory -Force -Path $out | Out-Null
# transcribe.dll and the ggml modules it loads, all from the install's bin/:
# the library's loader only looks in its own folder.
Copy-Item (Join-Path $stage 'bin/*.dll') $out
if (-not (Test-Path (Join-Path $out 'transcribe.dll'))) {
    throw "transcribe.dll was not produced in $stage/bin"
}

if ($vulkan -eq 'ON' -and -not (Test-Path (Join-Path $out 'ggml-vulkan.dll'))) {
    throw "ggml-vulkan.dll was not produced in $stage/bin"
}

# The Visual C++ runtime, from the toolset that built the DLLs.
$crt = Get-ChildItem (Join-Path $vs.Path 'VC/Redist/MSVC') -Recurse -Directory -Filter 'Microsoft.VC*.CRT' -ErrorAction SilentlyContinue |
    Where-Object { $_.Parent.Name -eq $Arch -and $_.FullName -notmatch 'onecore|debug_nonredist' } |
    Sort-Object FullName -Descending | Select-Object -First 1
if (-not $crt) { throw "no Visual C++ runtime found for $Arch to deploy beside transcribe.dll" }
Copy-Item (Join-Path $crt.FullName '*.dll') $out

# What was built, so build.ps1 knows when it is out of date.
Set-Content -Path (Join-Path $out 'built.txt') -Value "$built vulkan=$vulkan"

Write-Host "==> $out"
Get-ChildItem $out | ForEach-Object { Write-Host "    $($_.Name)" }
