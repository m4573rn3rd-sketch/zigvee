# build.ps1 — build, test and package Zigvee for Windows (x64).
#
#   .\windows\build.ps1            # release build + package into dist\Zigvee-windows-x64
#   .\windows\build.ps1 -Test      # also run the SwiftPM test suite first
#   .\windows\build.ps1 -Run       # build, package, then open the Zigvee desktop window
#   .\windows\build.ps1 -Zip       # also produce dist\zigvee-<version>-windows-x64.zip (binary-only)
#   .\windows\build.ps1 -Installer # also produce dist\Zigvee-<version>-Setup.exe (needs Inno Setup 6)
#
# Output folder layout (self-contained, no Swift install needed on the target PC):
#   dist\Zigvee-windows-x64\
#     zigvee.exe        CLI + MCP server + web server + desktop GUI backend
#     ZigveeApp.exe     what shortcuts open: starts zigvee.exe --gui with no console window
#     Zigvee.cmd        same thing, kept for people used to it
#     desktop\          desktop GUI files (HTML / CSS / JS)
#     music-engine\     local music generator (acestep.cpp), when it has been built
#     *.dll             Swift runtime libraries

param(
    [switch]$Test,
    [switch]$Run,
    [switch]$Zip,
    [switch]$Installer,
    [ValidateSet('release', 'debug')][string]$Configuration = 'release'
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Set-Location $repo
. (Join-Path $PSScriptRoot 'dev-env.ps1')

# `--build-system native`: SwiftPM's newer default build system does not pass the MSVC environment
# through to the compiler, which Swift needs to find Visual Studio 2026 (see dev-env.ps1).
function Invoke-Swift {
    param([string[]]$Arguments)
    # Run through cmd so swift's progress output on stderr is not treated as a PowerShell error.
    cmd.exe /d /c ("swift " + ($Arguments -join ' ') + " 2>&1")
    if ($LASTEXITCODE -ne 0) { throw "swift $($Arguments -join ' ') failed (exit $LASTEXITCODE)" }
}

if ($Test) {
    Write-Host '== swift test ==' -ForegroundColor Cyan
    Invoke-Swift @('test', '--build-system', 'native')
}

Write-Host "== swift build ($Configuration) ==" -ForegroundColor Cyan

# Icon and version details for both programs, taken from AppMetadata so there is one version number.
$version = [regex]::Match((Get-Content (Join-Path $repo 'zigvee\CLIOptions.swift') -Raw), 'static let version = "(\d+\.\d+\.\d+)"').Groups[1].Value
if (-not $version) { throw 'Could not read the version from zigvee\CLIOptions.swift.' }
$work = Join-Path $repo '.build\windows-resources'
New-Item -ItemType Directory -Force $work | Out-Null
function New-Resource {
    param([string]$Name, [string]$Description)
    $numbers = ($version -replace '\.', ',') + ',0'
    $icon = (Join-Path $PSScriptRoot 'zigvee.ico') -replace '\\', '\\'
    @"
1 ICON "$icon"
1 VERSIONINFO
FILEVERSION $numbers
PRODUCTVERSION $numbers
FILEOS 0x40004
FILETYPE 1
{
  BLOCK "StringFileInfo" { BLOCK "040904B0" {
    VALUE "CompanyName", "Brandon McClain"
    VALUE "FileDescription", "$Description"
    VALUE "FileVersion", "$version"
    VALUE "OriginalFilename", "$Name.exe"
    VALUE "ProductName", "Zigvee"
    VALUE "ProductVersion", "$version"
  } }
  BLOCK "VarFileInfo" { VALUE "Translation", 0x409, 1200 }
}
"@ | Set-Content -Path (Join-Path $work "$Name.rc") -Encoding ascii
    & rc.exe /nologo /fo (Join-Path $work "$Name.res") (Join-Path $work "$Name.rc") | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "rc.exe failed for $Name" }
}
New-Resource 'zigvee' 'Zigvee engine'
New-Resource 'ZigveeApp' 'Zigvee'

Invoke-Swift @('build', '-c', $Configuration, '--build-system', 'native', '-Xlinker', "`"$work\zigvee.res`"")

$launcher = Join-Path $work 'ZigveeApp.exe'
& cl.exe /nologo /W4 /O2 /MT /utf-8 "/Fo$work\launcher.obj" "/Fe$launcher" (Join-Path $PSScriptRoot 'launcher.c') `
    /link /SUBSYSTEM:WINDOWS (Join-Path $work 'ZigveeApp.res') user32.lib shell32.lib ole32.lib propsys.lib | Out-Host
if ($LASTEXITCODE -ne 0) { throw 'Building the launcher failed.' }

$exe = Join-Path $repo ".build\x86_64-unknown-windows-msvc\$Configuration\zigvee.exe"
if (-not (Test-Path $exe)) { throw "Build output not found: $exe" }

# --- package ---
$dist = Join-Path $repo 'dist\Zigvee-windows-x64'
if (Test-Path $dist) { Remove-Item -Recurse -Force $dist }
New-Item -ItemType Directory -Force $dist | Out-Null
Copy-Item $exe, $launcher $dist
Copy-Item (Join-Path $repo 'desktop') (Join-Path $dist 'desktop') -Recurse

# Swift runtime DLLs live next to swiftCore.dll (the Swift installer puts that folder on PATH).
$runtimeDir = $env:Path -split ';' | Where-Object { $_ -and (Test-Path (Join-Path $_ 'swiftCore.dll')) } | Select-Object -First 1
if (-not $runtimeDir) { throw 'Could not find the Swift runtime (swiftCore.dll) on PATH.' }
Copy-Item (Join-Path $runtimeDir '*.dll') $dist

# The Visual C++ runtime is normally already present on Windows 10/11; ship it too when available
# so the app also starts on a clean machine.
$vcRedist = Get-ChildItem (Join-Path $env:VCINSTALLDIR 'Redist\MSVC') -Recurse -Filter 'vcruntime140*.dll' -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match '\\x64\\Microsoft\.VC\d+\.CRT\\' }
foreach ($dll in $vcRedist) { Copy-Item $dll.FullName $dist -Force }

@'
@echo off
rem Zigvee desktop launcher: opens the Zigvee window. Close the window to quit.
start "" "%~dp0ZigveeApp.exe"
'@ | Set-Content -Path (Join-Path $dist 'Zigvee.cmd') -Encoding ascii

# The local music engine (built once by build-music-engine.ps1). Zigvee works without it, minus that one studio engine.
$music = Join-Path $repo '.build\music-engine'
if (Test-Path (Join-Path $music 'ace-synth.exe')) { Copy-Item $music (Join-Path $dist 'music-engine') -Recurse }
else { Write-Warning 'No music engine: run .\windows\build-music-engine.ps1 to include local songs in Music Studio.' }

$size = (Get-ChildItem $dist -Recurse -File | Measure-Object Length -Sum).Sum / 1MB
Write-Host ("Packaged {0} ({1:n1} MB)" -f $dist, $size) -ForegroundColor Green

if ($Zip) {
    $zipPath = Join-Path $repo "dist\zigvee-$version-windows-x64.zip"
    if (Test-Path $zipPath) { Remove-Item -Force $zipPath }
    Compress-Archive -Path $dist -DestinationPath $zipPath
    Write-Host "Zipped $zipPath" -ForegroundColor Green
}

if ($Installer) {
    $iscc = @("$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe", "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe") |
        Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $iscc) { throw 'Inno Setup 6 was not found: install it with  winget install JRSoftware.InnoSetup' }
    & $iscc /Qp "/DAppVersion=$version" (Join-Path $PSScriptRoot 'installer.iss') | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'Building the installer failed.' }
    Write-Host ("Installer {0}" -f (Join-Path $repo "dist\Zigvee-$version-Setup.exe")) -ForegroundColor Green
}

if ($Run) {
    Start-Process -FilePath (Join-Path $dist 'ZigveeApp.exe')
    Write-Host 'Zigvee desktop window launched.' -ForegroundColor Green
}
