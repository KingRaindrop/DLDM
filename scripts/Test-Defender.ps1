[CmdletBinding()]
param([string]$MinGW)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Toolchain.ps1"
$MinGW = Resolve-DldmMinGW $MinGW
$root = Split-Path -Parent $PSScriptRoot
$previous = $env:PATH
[void][IO.Directory]::CreateDirectory("$root\build")
Push-Location -LiteralPath "$root\build"
try {
    $env:PATH = "$MinGW\bin;$previous"
    $flags = @('-std=c++17','-Wall','-Wextra','-Wpedantic','-O2','-static','-DUNICODE','-D_UNICODE','-DNOMINMAX','-D_WIN32_WINNT=0x0A00')
    $sources = @("$root\src\desktop\windows\runner\defender_scan.cpp","$root\tests\defender_scan.cpp")
    & "$MinGW\bin\g++.exe" @flags @sources -lshell32 -lole32 -luuid -ladvapi32 -o defender-scan-test.exe
    if ($LASTEXITCODE) { throw 'Building the Defender tests failed.' }
    & .\defender-scan-test.exe
    if ($LASTEXITCODE) { throw 'Defender tests failed.' }
} finally {
    $env:PATH = $previous
    Pop-Location
}
