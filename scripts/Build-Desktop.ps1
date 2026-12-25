[CmdletBinding()]
param(
    [string]$FlutterSdk,
    [string]$SQLiteInclude,
    [string]$MinGW,
    [switch]$SkipEngine,
    [switch]$NoRestore,
    [switch]$Test,
    [switch]$Zip
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$client = Join-Path $root 'src\desktop'
if ($FlutterSdk) {
    $flutter = (Get-Item -LiteralPath (Join-Path $FlutterSdk 'bin\flutter.bat')).FullName
} else {
    $flutter = (Get-Command flutter.bat -CommandType Application -ErrorAction Stop).Source
}
if (!$SkipEngine) { & "$PSScriptRoot\Build.ps1" -MinGW $MinGW -SQLiteInclude $SQLiteInclude }
if (!(Test-Path -LiteralPath "$root\build\dldm.exe")) { throw 'Build the C++ engine first.' }
$originalPath = $env:Path
$originalCache = $env:PUB_CACHE
Push-Location -LiteralPath $client
try {
    $env:Path = "$(Split-Path -Parent $flutter);$originalPath"
    if (!$env:PUB_CACHE) { $env:PUB_CACHE = [Environment]::GetEnvironmentVariable('PUB_CACHE','User') }
    if (!$NoRestore) {
        & $flutter --no-version-check pub get
        if ($LASTEXITCODE) { throw 'Flutter dependency restore failed.' }
    }
    if ($Test) {
        & $flutter --no-version-check analyze --no-pub
        if ($LASTEXITCODE) { throw 'Flutter static analysis failed.' }
        & $flutter --no-version-check test --no-pub --reporter expanded
        if ($LASTEXITCODE) { throw 'Flutter tests failed.' }
    }
    & $flutter --no-version-check build windows --no-pub --release
    if ($LASTEXITCODE) { throw 'Windows desktop build failed.' }
    $bundle = Join-Path $client 'build\windows\x64\runner\Release'
    $target = Join-Path $root 'build\flutter'
    [void][IO.Directory]::CreateDirectory($target)
    $include = @('DldmDesktop.exe','DldmTray.exe','dldm.exe','flutter_windows.dll','data','chromium','LICENSE')
    foreach ($item in $include) {
        Copy-Item -LiteralPath (Join-Path $bundle $item) -Destination $target -Recurse -Force
    }
    if ($Zip) {
        # Reuse release allowlists. A running desktop app may have created local host manifests.
        $stage = & "$PSScriptRoot\Stage-Release.ps1" -Bundle $bundle
        $files = $include | ForEach-Object { Join-Path $stage.Payload $_ }
        Compress-Archive -LiteralPath $files -DestinationPath "$root\build\DLDM-Windows-x64.zip" -Force
    }
    Write-Output "Built $target\DldmDesktop.exe"
} finally {
    $env:Path = $originalPath
    $env:PUB_CACHE = $originalCache
    Pop-Location
}
