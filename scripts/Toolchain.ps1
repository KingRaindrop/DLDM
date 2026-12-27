# Shared discovery for Windows desktop builds. Explicit paths take precedence.
function Resolve-DldmMinGW([string]$Root) {
    if (!$Root) {
        $gxx = Get-Command g++.exe -CommandType Application -ErrorAction SilentlyContinue
        if (!$gxx) { throw 'Pass -MinGW <root> or add MinGW-w64 bin to PATH.' }
        $Root = Split-Path -Parent (Split-Path -Parent $gxx.Source)
    }
    $Root = (Get-Item -LiteralPath $Root).FullName
    foreach ($tool in 'gcc.exe','g++.exe','dlltool.exe') {
        if (!(Test-Path -LiteralPath "$Root\bin\$tool" -PathType Leaf)) {
            throw "Missing $tool in $Root\bin. Pass -MinGW <root> for x64 MinGW-w64."
        }
    }
    return $Root
}

function Resolve-DldmSQLiteInclude([string]$MinGW, [string]$SQLiteInclude) {
    $include = @(
        if ($SQLiteInclude) { $SQLiteInclude } else { "$MinGW\opt\include"; "$MinGW\include" }
    ) | Where-Object { Test-Path -LiteralPath "$_\sqlite3.h" -PathType Leaf } | Select-Object -First 1
    if (!$include) { throw 'Missing sqlite3.h. Pass -SQLiteInclude <directory containing sqlite3.h>.' }
    return (Get-Item -LiteralPath $include).FullName
}

function Get-DldmVisualStudio {
    $finder = Join-Path ([Environment]::GetEnvironmentVariable('ProgramFiles(x86)')) 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (Test-Path -LiteralPath $finder -PathType Leaf) {
        & $finder -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath | Select-Object -First 1
    }
}

function Find-DldmRuntime {
    $vs = Get-DldmVisualStudio
    if ($vs) {
        $redist = Join-Path $vs 'VC\Redist\MSVC'
        $versions = Get-ChildItem -LiteralPath $redist -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^\d+\.\d+\.\d+$' } |
            Sort-Object { [version]$_.Name } -Descending
        foreach ($folder in $versions) {
            $crt = Join-Path $folder.FullName 'x64\Microsoft.VC143.CRT'
            if (Test-Path -LiteralPath "$crt\msvcp140.dll" -PathType Leaf) { return $crt }
        }
    }
    throw 'Install the Visual C++ 2022 x64 runtime development files or pass -RuntimeSource <Microsoft.VC143.CRT directory>.'
}
