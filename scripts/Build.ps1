[CmdletBinding()]
param(
    [string]$MinGW,
    [string]$SQLiteInclude,
    [switch]$DebugBuild
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Toolchain.ps1"
$MinGW = Resolve-DldmMinGW $MinGW
$root = Split-Path -Parent $PSScriptRoot
$compiler = Join-Path $MinGW 'bin\g++.exe'
$dlltool = Join-Path $MinGW 'bin\dlltool.exe'
$include = @(
    if ($SQLiteInclude) { $SQLiteInclude } else { "$MinGW\opt\include"; "$MinGW\include" }
) | Where-Object { Test-Path -LiteralPath "$_\sqlite3.h" -PathType Leaf } | Select-Object -First 1
if (!$include) { throw 'Missing sqlite3.h. Pass -SQLiteInclude <directory containing sqlite3.h>.' }
$include = (Get-Item -LiteralPath $include).FullName
$previous = $env:PATH
Push-Location -LiteralPath $root
try {
    $env:PATH = "$MinGW\bin;$previous"
    New-Item -ItemType Directory -Path build -Force | Out-Null
    & "$PSScriptRoot\Build-Curl.ps1" -MinGW $MinGW
    [void][IO.Directory]::CreateDirectory("$root\build\LICENSE")
    foreach ($notice in 'curl.txt','THIRD-PARTY-NOTICES.txt') {
        Copy-Item -LiteralPath "$root\LICENSE\$notice" -Destination "$root\build\LICENSE\$notice" -Force
    }
    & $dlltool -d src/core/winsqlite3.def -l build/libwinsqlite3.a -m i386:x86-64
    if ($LASTEXITCODE) { throw 'Creating Windows SQLite import library failed.' }
    $flags = @('-std=c++17','-Wall','-Wextra','-Wpedantic','-DUNICODE','-D_UNICODE','-D_WIN32_WINNT=0x0A00','-DNOMINMAX','-municode','-static','-idirafter',$include)
    $version = (Select-String -LiteralPath 'src/desktop/pubspec.yaml' -Pattern '^version: (\d+\.\d+\.\d+)\+\d+$').Matches.Groups[1].Value
    if (!$version) { throw 'Invalid desktop version' }
    $flags += "-DDLDM_VERSION=$version"
    $flags += @('-DCURL_STATICLIB','-I','build/curl-8.24.0/include')
    if ($DebugBuild) { $flags += @('-g','-O0') } else { $flags += @('-O2','-s') }
    $sources = @(Get-ChildItem -Path 'src/core/*.cpp','src/network/*.cpp' -File | Sort-Object FullName | Select-Object -ExpandProperty FullName)
    $libraries = @('build/libwinsqlite3.a','build/curl-static/lib/libcurl.a','-lwinhttp','-ladvapi32',
                   '-lnormaliz','-lbcrypt','-lcrypt32','-lsecur32','-lws2_32','-liphlpapi')
    & $compiler @flags @sources @libraries -o build/dldm.exe
    if ($LASTEXITCODE) { throw 'Building dldm.exe failed. Stop active downloads before rebuilding.' }
    Write-Host "Built $root\build\dldm.exe"
} finally {
    Pop-Location
    $env:PATH = $previous
}
