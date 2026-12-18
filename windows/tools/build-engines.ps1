<#
.SYNOPSIS
    Build the engines\ directory: Silero VAD (pause detection for long
    dictation) and, with -ExperimentalLlmHost, the local LLM host -- each
    once per CPU instruction-set profile.

.DESCRIPTION
    Both come from the vendored sources the macOS app is built from
    (swift/Sources/silero_vad, swift/Sources/llama_cpp_host), through
    windows\native\engines\CMakeLists.txt, without -march=native or any
    host tuning. The staged tree is the layout superdictate\hardware.py and
    superdictate\vad.py select from at run time (by CPUID/XGETBV, before
    anything is started or loaded):

        engines\silero-vad.dll                        /arch:AVX2
        engines\silero-vad-x64.dll                    x64 baseline (SSE2)
        engines\LICENSE-*.txt                         upstream notices

    and with -ExperimentalLlmHost also

        engines\llm-host\avx2\lexomorph-llm-host.exe     /arch:AVX2
        engines\llm-host\avx\lexomorph-llm-host.exe      /arch:AVX (Ivy Bridge)
        engines\llm-host\baseline\lexomorph-llm-host.exe x64 baseline
        engines\vulkan-shaders\*.spv                  with -Vulkan only (shared)

    Every binary is checked: no VC runtime, no ggml/llama DLL, and
    vulkan-1.dll only as a delay-load import, so no variant can resolve a
    DLL of another one or anything on PATH. Lexomorph.spec copies engines\
    as is, and the Inno installer packs the PyInstaller output: one
    installer carries every variant.

    Needs Visual Studio 2022 (or Build Tools) with the C++ workload and
    CMake 3.20+; -Vulkan also needs the Vulkan SDK (build time only).

.EXAMPLE
    .\tools\build-engines.ps1
    .\tools\build-engines.ps1 -ExperimentalLlmHost            # CPU LLM hosts
    .\tools\build-engines.ps1 -ExperimentalLlmHost -Vulkan    # + GPU
#>
[CmdletBinding()]
param(
    [switch]$ExperimentalLlmHost,
    [switch]$Vulkan
)

$ErrorActionPreference = "Stop"
if ($Vulkan -and -not $ExperimentalLlmHost) { throw "-Vulkan applies to the LLM host: add -ExperimentalLlmHost" }

$WindowsDir = Split-Path -Parent $PSScriptRoot
$RepoRoot = Split-Path -Parent $WindowsDir
$SourceDir = Join-Path $WindowsDir "native\engines"
$BuildDir = Join-Path $SourceDir "build"
$Stage = Join-Path $WindowsDir "engines"
$Llama = Join-Path $RepoRoot "swift\Sources\llama_cpp_host\upstream"
$Vad = Join-Path $RepoRoot "swift\Sources\silero_vad"

$vs = $null
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
if (Test-Path $vswhere) {
    $vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
}
$cmake = Get-Command cmake -ErrorAction SilentlyContinue
if (-not $cmake -and $vs) {
    $candidate = Join-Path $vs "Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe"
    if (Test-Path $candidate) { $cmake = Get-Item $candidate }
}
if (-not $cmake) { throw "cmake not found: install CMake or the Visual Studio C++ workload" }
$cmakeExe = if ($cmake -is [System.Management.Automation.CommandInfo]) { $cmake.Source } else { $cmake.FullName }

if ($Vulkan -and -not $env:VULKAN_SDK) {
    # The SDK installer sets VULKAN_SDK machine-wide; a shell opened before
    # the install does not see it yet.
    $sdk = Get-ChildItem "C:\VulkanSDK" -Directory -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -Last 1
    if (-not $sdk) { throw "Vulkan SDK not found: install it (winget install KhronosGroup.VulkanSDK)" }
    $env:VULKAN_SDK = $sdk.FullName
}

$onOff = { param($flag) if ($flag) { "ON" } else { "OFF" } }
Write-Host "Configuring windows\native\engines..." -ForegroundColor Cyan
& $cmakeExe -S $SourceDir -B $BuildDir -A x64 `
    "-DSD_LLM_HOST=$(& $onOff $ExperimentalLlmHost)" `
    "-DSD_LLM_VULKAN=$(& $onOff $Vulkan)" | Out-Host
if ($LASTEXITCODE) { throw "CMake configure failed" }

Write-Host "Building..." -ForegroundColor Cyan
& $cmakeExe --build $BuildDir --config Release --parallel | Out-Host
if ($LASTEXITCODE) { throw "CMake build failed" }

# Must match superdictate\hardware.py (LLM_HOST_VARIANTS) and vad.py.
$LlmVariants = @("avx2", "avx", "baseline")
$VadDlls = @("silero-vad.dll", "silero-vad-x64.dll")

if (Test-Path $Stage) { Remove-Item $Stage -Recurse -Force }
New-Item -ItemType Directory -Path $Stage | Out-Null
$binaries = @()
foreach ($dll in $VadDlls) {
    Copy-Item (Join-Path $BuildDir "Release\$dll") $Stage
    $binaries += $dll
}
Copy-Item (Join-Path $Vad "upstream\LICENSE-ggml.txt") $Stage
Copy-Item (Join-Path $Vad "upstream-vad\LICENSE-whisper-cpp.txt") $Stage
Copy-Item (Join-Path $Vad "upstream-vad\LICENSE-silero-vad.txt") $Stage
if ($ExperimentalLlmHost) {
    foreach ($id in $LlmVariants) {
        $dir = Join-Path $Stage "llm-host\$id"
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Copy-Item (Join-Path $BuildDir "llm-host\$id\lexomorph-llm-host.exe") $dir
        $binaries += "llm-host\$id\lexomorph-llm-host.exe"
    }
    Copy-Item (Join-Path $Llama "LICENSE-llama-cpp.txt") $Stage
    if ($Vulkan) {
        Copy-Item (Join-Path $Llama "ggml-vulkan\vulkan-shaders") (Join-Path $Stage "vulkan-shaders") -Recurse
    }
}

# Everything must run on a machine with nothing but Windows and (for the
# GPU) a driver: no VC++ redistributable, no Vulkan SDK, no DLL that another
# variant or PATH could supply. dumpbin /dependents lists normal imports
# and, under a separate heading, delay-load imports; vulkan-1.dll may only
# be in the second list.
$dumpbin = $null
if ($vs) {
    $dumpbin = Get-ChildItem (Join-Path $vs "VC\Tools\MSVC\*\bin\Hostx64\x64\dumpbin.exe") -ErrorAction SilentlyContinue | Select-Object -First 1
}
if (-not $dumpbin) {
    throw "dumpbin not found: the import check of the engines cannot run"
}
foreach ($binary in $binaries) {
    $normal = @(); $delayed = @(); $section = "none"
    foreach ($line in (& $dumpbin.FullName /nologo /dependents (Join-Path $Stage $binary))) {
        if ($line -match 'has the following dependencies') { $section = "normal"; continue }
        if ($line -match 'has the following delay load dependencies') { $section = "delay"; continue }
        if ($line -match '^\s+Summary') { $section = "none"; continue }
        if ($line -match '^\s+(\S+\.dll)\s*$') {
            if ($section -eq "normal") { $normal += $Matches[1] }
            elseif ($section -eq "delay") { $delayed += $Matches[1] }
        }
    }
    Write-Host ("$binary imports: " + ($normal -join ", ") + "; delay-load: " + ($delayed -join ", ")) -ForegroundColor DarkGray
    $bad = $normal | Where-Object { $_ -match '^(vcruntime|msvcp|ucrtbase|ggml|llama|vulkan-1)' -or $_ -match '^api-ms-win-crt' }
    if ($bad) { throw "$binary imports DLLs it must not: $($bad -join ', ')" }
    $badDelay = $delayed | Where-Object { $_ -notmatch '^vulkan-1\.dll$' }
    if ($badDelay) { throw "$binary delay-loads unexpected DLLs: $($badDelay -join ', ')" }
}

# The baseline host runs on any x64 CPU, so it is the one smoke-tested here
# (the others may not run on the build machine).
if ($ExperimentalLlmHost) {
    $baseline = Join-Path $Stage "llm-host\baseline\lexomorph-llm-host.exe"
    & $baseline --list-devices | Out-Host
    if ($LASTEXITCODE) { throw ("baseline host --list-devices failed (exit 0x{0:X8})" -f $LASTEXITCODE) }
}
Write-Host "Staged engines into $Stage" -ForegroundColor Green
