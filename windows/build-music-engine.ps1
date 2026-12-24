# build-music-engine.ps1 — builds the local music engine (acestep.cpp, MIT license) into .build\music-engine.
#
#   .\windows\build-music-engine.ps1
#
# Needed once per PC, and again only when $commit changes. build.ps1 then ships the folder with the app.
# Needs: git, Python (for CMake and Ninja, installed into a private folder), the Vulkan SDK
#        (winget install KhronosGroup.VulkanSDK) and the same Visual Studio tools as Zigvee.
#
# Backends are separate DLLs picked at run time, so one build works with any graphics card, with none, and on
# older processors.

param([string]$Source)   # an existing checkout to build instead of downloading

$ErrorActionPreference = 'Stop'
$commit = 'dea01b490beb0a58dfd6d4b8d37bfb8392236176'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'dev-env.ps1')

$sdk = [Environment]::GetEnvironmentVariable('VULKAN_SDK', 'Machine')
if (-not $sdk) { throw 'The Vulkan SDK was not found: install it with  winget install KhronosGroup.VulkanSDK' }
$env:VULKAN_SDK = $sdk

function Invoke-Tool {
    param([string]$Command)
    cmd.exe /d /c "$Command 2>&1" | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "Failed (exit $LASTEXITCODE): $Command" }
}

$work = Join-Path $repo '.build\music-engine-build'
New-Item -ItemType Directory -Force $work | Out-Null
if (-not $Source) {
    $Source = Join-Path $work 'src'
    if (-not (Test-Path (Join-Path $Source '.git'))) { Invoke-Tool "git clone --no-checkout https://github.com/ServeurpersoCom/acestep.cpp.git `"$Source`"" }
    Invoke-Tool "git -C `"$Source`" fetch --depth 1 origin $commit"
    Invoke-Tool "git -C `"$Source`" checkout --force $commit"
    Invoke-Tool "git -C `"$Source`" submodule update --init --recursive --depth 1"
}

$tools = Join-Path $work 'tools'
if (-not (Test-Path "$tools\Scripts\cmake.exe")) {
    Invoke-Tool "python -m venv `"$tools`""
    Invoke-Tool "`"$tools\Scripts\python.exe`" -m pip install -q cmake ninja"
}
$env:Path = "$tools\Scripts;$sdk\Bin;$env:Path"

$out = Join-Path $work 'out'
$jobs = [Math]::Max(2, [Environment]::ProcessorCount - 4)
Invoke-Tool ("cmake -S `"$Source`" -B `"$out`" -G Ninja -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON -DGGML_VULKAN=ON " +
    "-DGGML_BACKEND_DL=ON -DGGML_CPU_ALL_VARIANTS=ON -DGGML_NATIVE=OFF -DGGML_OPENMP=OFF")
Invoke-Tool "cmake --build `"$out`" -j $jobs --target ace-lm ace-synth"

$engine = Join-Path $repo '.build\music-engine'
if (Test-Path $engine) { Remove-Item -Recurse -Force $engine }
New-Item -ItemType Directory -Force $engine | Out-Null
Get-ChildItem $out -Recurse -Include 'ace-lm.exe', 'ace-synth.exe', 'ggml*.dll' | Where-Object FullName -notmatch 'CMakeFiles' |
    ForEach-Object { Copy-Item $_.FullName $engine -Force }
"acestep.cpp $commit`r`nhttps://github.com/ServeurpersoCom/acestep.cpp`r`n`r`n" + (Get-Content (Join-Path $Source 'LICENSE') -Raw) + "`r`n`r`nggml`r`n`r`n" + (Get-Content (Join-Path $Source 'ggml\LICENSE') -Raw) |
    Set-Content (Join-Path $engine 'LICENSE.txt') -Encoding ascii
Write-Host "Music engine ready: $engine" -ForegroundColor Green
