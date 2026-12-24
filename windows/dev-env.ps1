# dev-env.ps1 — dot-source this before running `swift build` / `swift test` on Windows:
#
#     . .\windows\dev-env.ps1
#
# Why: the Swift 6.x toolchain's clang does not auto-detect Visual Studio 2026 (v18), so without the
# MSVC environment it fails with "'stdlib.h' file not found". This imports the variables that
# vcvars64.bat sets (INCLUDE, LIB, VCToolsInstallDir, WindowsSdkDir, ...) into the current session
# and makes sure the Swift toolchain is on PATH.

$ErrorActionPreference = 'Stop'

# Pick up PATH/SDKROOT written by the Swift installer even if this shell was opened before it ran.
$machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
$env:Path = "$machinePath;$userPath"
$sdkRoot = [Environment]::GetEnvironmentVariable('SDKROOT', 'User')
if (-not $sdkRoot) { $sdkRoot = [Environment]::GetEnvironmentVariable('SDKROOT', 'Machine') }
if ($sdkRoot) { $env:SDKROOT = $sdkRoot }

$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
if (-not (Test-Path $vswhere)) { throw 'vswhere.exe not found: install Visual Studio (or Build Tools) with the C++ x64 tools + Windows SDK.' }
$vsPath = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (-not $vsPath) { throw 'No Visual Studio instance with the "MSVC x64/x86 build tools" component was found.' }
$vcvars = Join-Path $vsPath 'VC\Auxiliary\Build\vcvars64.bat'

# Run vcvars64.bat in cmd and copy the resulting environment into this PowerShell session.
$dump = cmd.exe /d /c "`"$vcvars`" >nul 2>&1 && set"
foreach ($line in $dump) {
    $i = $line.IndexOf('=')
    if ($i -gt 0) {
        Set-Item -Path ("Env:" + $line.Substring(0, $i)) -Value $line.Substring($i + 1)
    }
}

if (-not (Get-Command swift -ErrorAction SilentlyContinue)) { throw 'swift.exe is not on PATH: install it with  winget install Swift.Toolchain' }
Write-Host ("Zigvee dev shell ready: " + ((swift --version 2>&1 | Select-Object -First 1)) + " | MSVC " + $env:VCToolsVersion + " | Windows SDK " + $env:WindowsSDKVersion)
