# Stage only files shipped by DLDM. No registry or user profile is consulted.
[CmdletBinding()]
param(
    [Alias('StageRoot')][string]$Stage,
    [Alias('Source')][string]$Bundle,
    [Alias('CrtDir')][string]$RuntimeSource
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
if (!$Stage) { $Stage = Join-Path $root 'build\stage' }
if (!$Bundle) { $Bundle = Join-Path $root 'src\desktop\build\windows\x64\runner\Release' }
$Stage = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Stage)
$Bundle = (Get-Item -LiteralPath $Bundle).FullName
. "$PSScriptRoot\Toolchain.ps1"
if (!$RuntimeSource) { $RuntimeSource = Find-DldmRuntime }
$RuntimeSource = (Get-Item -LiteralPath $RuntimeSource).FullName
$payload = Join-Path $Stage 'payload'
$runtime = Join-Path $Stage 'runtime'
$include = Join-Path $Stage 'directories.inc'

$files = @(
    'DldmDesktop.exe', 'DldmTray.exe', 'dldm.exe', 'flutter_windows.dll',
    'data\app.so', 'data\icudtl.dat',
    'data\flutter_assets\AssetManifest.bin',
    'data\flutter_assets\FontManifest.json',
    'data\flutter_assets\NativeAssetsManifest.json',
    'data\flutter_assets\NOTICES.Z',
    'data\flutter_assets\fonts\MaterialIcons-Regular.otf',
    'data\flutter_assets\packages\material_ui\shaders\ink_sparkle.frag',
    'data\flutter_assets\shaders\ink_sparkle.frag',
    'data\flutter_assets\shaders\stretch_effect.frag',
    'chromium\accent.js', 'chromium\confirm.html', 'chromium\confirm.js',
    'chromium\handoff.js', 'chromium\i18n.js', 'chromium\manifest.json',
    'chromium\options.html', 'chromium\options.js', 'chromium\rules.js',
    'chromium\theme.css', 'chromium\worker.js',
    'chromium\locales\en.js', 'chromium\locales\zh.js',
    'chromium\_locales\en\messages.json',
    'chromium\_locales\zh_CN\messages.json',
    'chromium\_locales\zh_TW\messages.json',
    'LICENSE\curl.txt', 'LICENSE\THIRD-PARTY-NOTICES.txt'
)
$crt = @('msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll')
$directories = @(
    foreach ($name in $files) {
        $parent = [IO.Path]::GetDirectoryName($name)
        while ($parent) {
            $parent
            $parent = [IO.Path]::GetDirectoryName($parent)
        }
    }
)
$directories = @($directories | Sort-Object -Unique)

function Assert-RegularTree([string]$Path, [string[]]$Allowed) {
    # Inno uses a recursive wildcard. Do not ship stale or unexpected files
    # even after an interrupted prior build. Reject links before descending.
    if (!(Test-Path -LiteralPath $Path)) { return }
    $base = Get-Item -LiteralPath $Path -Force
    if (!$base.PSIsContainer -or ($base.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Expected an ordinary directory: $Path"
    }
    $todo = [Collections.Generic.Stack[string]]::new()
    $todo.Push($base.FullName)
    while ($todo.Count) {
        foreach ($item in Get-ChildItem -LiteralPath $todo.Pop() -Force) {
            $relative = $item.FullName.Substring($base.FullName.Length + 1)
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $Allowed -notcontains $relative) {
                throw "Unlisted or linked file in staging source: $($item.FullName). Use a fresh build/stage directory."
            }
            if ($item.PSIsContainer) { $todo.Push($item.FullName) }
        }
    }
}

function Assert-WindowsX64([string]$Path) {
    $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($Path))
    try {
        if ($reader.ReadUInt16() -ne 0x5A4D) { throw "Not a PE file: $Path" }
        $reader.BaseStream.Position = 60
        $offset = $reader.ReadUInt32()
        $reader.BaseStream.Position = $offset
        if ($reader.ReadUInt32() -ne 0x4550 -or $reader.ReadUInt16() -ne 0x8664) {
            throw "Expected an x64 Windows binary: $Path"
        }
    } finally { $reader.Dispose() }
}

function Publish-StagedFile([string]$Temp, [string]$Path) {
    if ([IO.File]::Exists($Path)) {
        # Replace instead of writing through an existing name or hard link.
        [IO.File]::Replace($Temp, $Path, [System.Management.Automation.Language.NullString]::Value)
    } else {
        [IO.File]::Move($Temp, $Path)
    }
}

function Copy-StagedFiles([string]$Source, [string]$Dest, [string[]]$Names) {
    [long]$sum = 0
    foreach ($name in $Names) {
        $from = Join-Path $Source $name
        $to = Join-Path $Dest $name
        $item = Get-Item -LiteralPath $from -Force
        if ($item.PSIsContainer -or !$item.Length -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Bad release input: $from"
        }
        if ($name -match '\.(exe|dll)$') { Assert-WindowsX64 $from }
        $sum += $item.Length
        $digest = (Get-FileHash -Algorithm SHA256 -LiteralPath $from).Hash
        if ([IO.File]::Exists($to) -and (Get-FileHash -Algorithm SHA256 -LiteralPath $to).Hash -eq $digest) {
            continue
        }
        $temp = $to + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
        [IO.File]::Copy($from, $temp, $false)
        if ((Get-FileHash -Algorithm SHA256 -LiteralPath $temp).Hash -ne $digest) {
            throw "Staging copy failed verification: $name"
        }
        Publish-StagedFile $temp $to
    }
    return $sum
}

foreach ($source in @($Bundle, $RuntimeSource)) {
    if (($Stage + '\').StartsWith($source + '\', [StringComparison]::OrdinalIgnoreCase) -or
        ($source + '\').StartsWith($Stage + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The staging directory must be separate from both input directories.'
    }
}
for ($dir = [IO.DirectoryInfo]::new($Stage); $null -ne $dir; $dir = $dir.Parent) {
    if ($dir.Exists -and ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Refusing a staging path through a reparse point: $dir"
    }
}
# native_assets.json is a build artifact already copied into flutter_assets.
Assert-RegularTree $Bundle ($files + $directories + @('native_assets.json'))
Assert-RegularTree $payload ($files + $directories)
Assert-RegularTree $runtime $crt
[void][IO.Directory]::CreateDirectory($runtime)
[void][IO.Directory]::CreateDirectory($payload)
foreach ($name in $directories) { [void][IO.Directory]::CreateDirectory((Join-Path $payload $name)) }
$payloadBytes = Copy-StagedFiles $Bundle $payload $files
$runtimeBytes = Copy-StagedFiles $RuntimeSource $runtime $crt
$lines = @(foreach ($name in $directories) { "if IsLink(Path + '\$name') then Result := False;" })
$temp = $include + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
[IO.File]::WriteAllLines($temp, [string[]]$lines, [Text.UTF8Encoding]::new($false))
Publish-StagedFile $temp $include
Assert-RegularTree $payload ($files + $directories)
Assert-RegularTree $runtime $crt
[pscustomobject]@{
    Stage = $Stage
    Payload = $payload
    Runtime = $runtime
    PayloadBytes = $payloadBytes
    RuntimeBytes = $runtimeBytes
    Files = $files
    RuntimeFiles = $crt
}
