# Build and verify the standard DLDM Windows x64 release. PowerShell 5.1+.
[CmdletBinding()]
param(
    [switch]$SkipBuild,
    [switch]$NoRestore,
    [string]$ISCC,
    [string]$FlutterSdk,
    [string]$MinGW,
    [string]$SQLiteInclude,
    [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9_-]{0,40}$')][string]$CandidateName,
    [string]$RuntimeSource,
    [string]$TestSigningThumbprint
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$client = Join-Path $root 'src\desktop'
$release = Join-Path $root 'release'
$product = 'Direct Link Download Manager'

function Resolve-Inno7 {
    if ($ISCC) {
        $path = (Get-Item -LiteralPath $ISCC).FullName
    } else {
        $choices = @(
            Join-Path $root 'build\tools\Inno7\ISCC.exe'
            foreach ($base in @($env:ProgramFiles, [Environment]::GetEnvironmentVariable('ProgramFiles(x86)'), $env:LOCALAPPDATA)) {
                if ($base) {
                    Join-Path $base 'Inno Setup 7\ISCC.exe'
                    Join-Path $base 'Programs\Inno Setup 7\ISCC.exe'
                }
            }
            $found = Get-Command ISCC.exe -CommandType Application -ErrorAction SilentlyContinue
            if ($found) { $found.Source }
        )
        $path = $choices | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
        if (!$path) { throw 'Inno Setup 7 not found. Pass -ISCC with the full path to ISCC.exe.' }
    }
    # ISCC.exe itself can have file version 0.0.0.0. Query its compiler engine.
    $engine = (& $path --version | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or $engine -notmatch '^7\.\d+\.\d+\b') {
        throw "Expected Inno Setup 7 at $path, got '$engine'"
    }
    Write-Host "Inno Setup $engine ($path)"
    return $path
}

function Assert-ReleaseVersion([string]$Path, [string]$Expected) {
    $pe = [Diagnostics.FileVersionInfo]::GetVersionInfo($Path)
    $actual = '{0}.{1}.{2}.{3}' -f $pe.FileMajorPart, $pe.FileMinorPart, $pe.FileBuildPart, $pe.FilePrivatePart
    if ($actual -ne $Expected -or $pe.ProductName.TrimEnd() -cne $product) {
        throw "Expected $product $Expected in $Path. Found '$($pe.ProductName)' $actual."
    }
    $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($Path))
    try {
        $reader.BaseStream.Position = 60
        $offset = $reader.ReadUInt32()
        $reader.BaseStream.Position = $offset
        if ($reader.ReadUInt32() -ne 0x4550 -or $reader.ReadUInt16() -ne 0x8664) {
            throw "Not an x64 Windows PE: $Path"
        }
    } finally { $reader.Dispose() }
}

function New-PortableArchive([string]$ZipPath, $InputStage) {
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $entries = [ordered]@{}
    $entries.Add('DLDM.portable', (Join-Path $root 'installer\DLDM.portable'))
    foreach ($name in $InputStage.Files) {
        $entries.Add($name.Replace('\', '/'), (Join-Path $InputStage.Payload $name))
    }
    foreach ($name in $InputStage.RuntimeFiles) {
        $entries.Add($name, (Join-Path $InputStage.Runtime $name))
    }
    $zip = [IO.Compression.ZipFile]::Open($ZipPath, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($name in $entries.Keys) {
            [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                $zip, $entries[$name], $name, [IO.Compression.CompressionLevel]::Optimal)
        }
    } finally { $zip.Dispose() }

    # Check names as well as contents, including the Chromium _locales tree.
    $zip = [IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        $seen = @{}
        foreach ($entry in $zip.Entries) {
            $name = $entry.FullName
            if ($entries.Keys -cnotcontains $name -or $seen.ContainsKey($name)) {
                throw "Unexpected or duplicate ZIP member: $name"
            }
            $seen.Add($name, $true)
            $stream = $entry.Open()
            try {
                $hash = (Get-FileHash -Algorithm SHA256 -InputStream $stream).Hash
            } finally { $stream.Dispose() }
            if ($hash -ne (Get-FileHash -Algorithm SHA256 -LiteralPath $entries[$name]).Hash) {
                throw "Bad ZIP member: $name"
            }
        }
        if ($seen.Count -ne $entries.Count) { throw 'Incomplete portable ZIP archive.' }
        Write-Host "Verified all $($seen.Count) portable files."
    } finally { $zip.Dispose() }
}

function Assert-ReleaseHashes([string]$Folder, [string[]]$Names) {
    $rows = [IO.File]::ReadAllLines((Join-Path $Folder 'SHA256SUMS.txt'))
    if ($rows.Count -ne $Names.Count) { throw 'Unexpected checksum count.' }
    for ($i = 0; $i -lt $Names.Count; $i++) {
        $file = Join-Path $Folder $Names[$i]
        $digest = (Get-FileHash -Algorithm SHA256 -LiteralPath $file).Hash.ToLowerInvariant()
        if ($rows[$i] -cne "$digest  $($Names[$i])") { throw "Checksum mismatch: $file" }
    }
}

$manifest = [IO.File]::ReadAllText((Join-Path $client 'pubspec.yaml'))
$parsed = [regex]::Match($manifest, '(?m)^version:\s*(\d+\.\d+\.\d+)\+(\d+)\s*$')
if (!$parsed.Success) { throw 'Expected version: major.minor.patch+build in pubspec.yaml.' }
$version = $parsed.Groups[1].Value
$revision = $parsed.Groups[2].Value
if ($CandidateName) {
    $candidate = Join-Path $root ("build\qa-" + $version.Replace('.','') + "\" + $CandidateName)
    $release = Join-Path $candidate 'dist'
    if (Test-Path -LiteralPath $release) { throw "Use a new private candidate name: $release" }
}
$ISCC = Resolve-Inno7
$sign = ![string]::IsNullOrWhiteSpace($TestSigningThumbprint)
$support = @('SHA256SUMS.txt')
if ($sign) {
    . "$PSScriptRoot\Signing.ps1"
    Initialize-DldmVerification
    $cert = Get-DldmCertificate $TestSigningThumbprint
    $tool = Get-DldmSignTool
    $pin = Get-DldmCertificatePin $cert
    $support += 'SHA256SUMS.txt.p7s','DLDM-Test.cer'
    Write-Host "Test certificate SHA-256: $pin"
} elseif (Test-Path -LiteralPath (Join-Path $release 'SHA256SUMS.txt.p7s')) {
    throw 'Refusing to replace a signed release with an unsigned build. Supply -TestSigningThumbprint or archive the release first.'
}
if (!$SkipBuild) {
    & "$PSScriptRoot\Build-Desktop.ps1" -Test -NoRestore:$NoRestore -FlutterSdk $FlutterSdk -MinGW $MinGW -SQLiteInclude $SQLiteInclude
}
$stageArgs = @{}
if ($CandidateName) { $stageArgs.Stage = Join-Path $candidate 'stage' }
if ($RuntimeSource) { $stageArgs.RuntimeSource = $RuntimeSource }
$stage = & "$PSScriptRoot\Stage-Release.ps1" @stageArgs
foreach ($app in @('DldmDesktop.exe', 'DldmTray.exe')) {
    Assert-ReleaseVersion (Join-Path $stage.Payload $app) "$version.$revision"
}
if ($sign) { Protect-DldmPrograms $stage $cert $tool }
# Package privately. A failed build or integrity check must not replace a
# published download. Never include the developer's browser host manifests.
$work = Join-Path $stage.Stage ('dist-' + [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($work)
$names = @("DLDM-$version-Setup-x64.exe", "DLDM-$version-Portable-x64.zip")
$setup = Join-Path $work $names[0]
$zipPath = Join-Path $work $names[1]
New-PortableArchive $zipPath $stage
$compilerArgs = @(
    '--quiet'
    "--output-dir=$work"
    "--define=Version=$version"
    "--define=Payload=$($stage.Payload)"
    "--define=Runtime=$($stage.Runtime)"
    "--define=PayloadBytes=$($stage.PayloadBytes)"
    "--define=RuntimeBytes=$($stage.RuntimeBytes)"
    "--include-dirs=$($stage.Stage)"
    if ($sign) { Get-DldmInnoSigning $tool $cert }
    (Join-Path $root 'installer\DLDM.iss')
)
& $ISCC @compilerArgs
if ($LASTEXITCODE -ne 0) { throw "Inno Setup compilation failed ($LASTEXITCODE)." }
Assert-ReleaseVersion $setup "$version.0"
$rows = @(foreach ($name in $names) {
    $digest = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $work $name)).Hash.ToLowerInvariant()
    "$digest  $name"
})
[IO.File]::WriteAllLines((Join-Path $work 'SHA256SUMS.txt'), [string[]]$rows, [Text.Encoding]::ASCII)
Assert-ReleaseHashes $work $names
if ($sign) {
    Write-DldmSignature $work $cert
    if ($CandidateName) {
        & "$root\tests\verify_release.ps1" -Folder $work -CertificateSha256 $pin
        if ($LASTEXITCODE) { throw 'Signed release negative tests failed' }
    }
    & "$PSScriptRoot\Verify-Release.ps1" -Folder $work -CertificateSha256 $pin
}

[void][IO.Directory]::CreateDirectory($release)
if ((Get-Item -LiteralPath $release -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
    throw "Refusing a linked release directory: $release"
}
$old = @(Get-ChildItem -LiteralPath $release -Force)
foreach ($item in $old) {
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        ($support -notcontains $item.Name -and
         $item.Name -notmatch '^DLDM-\d+\.\d+\.\d+-(Setup-x64\.exe|Portable-x64\.zip)$')) {
        throw "Unexpected file in release directory. Leave it untouched: $($item.FullName)"
    }
}
foreach ($name in ($names + $support)) {
    $from = Join-Path $work $name
    $to = Join-Path $release $name
    if ([IO.File]::Exists($to)) {
        [IO.File]::Replace($from, $to, [System.Management.Automation.Language.NullString]::Value)
    } else {
        [IO.File]::Move($from, $to)
    }
}
Assert-ReleaseHashes $release $names
if ($sign) { & "$PSScriptRoot\Verify-Release.ps1" -Folder $release -CertificateSha256 $pin }
# Only retire versioned files from the dedicated output directory, after the
# new release verifies. No recursive cleanup and no changes to other folders.
foreach ($item in $old) {
    if ($support -notcontains $item.Name -and $names -notcontains $item.Name) {
        Remove-Item -LiteralPath $item.FullName -ErrorAction Stop
    }
}
[IO.Directory]::Delete($work, $false)
Write-Host "Verified DLDM $version release in $release"
$rows
