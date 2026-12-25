[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][ValidateSet('Chrome','Edge')][string]$Browser,
    [switch]$Unregister
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$exe = Join-Path $root 'build\dldm.exe'
$hostName = 'com.dldm.bridge'
$product = if ($Browser -eq 'Chrome') { 'Google\Chrome' } else { 'Microsoft\Edge' }
$key = "HKCU:\Software\$product\NativeMessagingHosts\$hostName"
$file = Join-Path $root "build\$hostName.$Browser.json"
if ($Unregister) {
    if (Test-Path -LiteralPath $key) {
        $existing = (Get-Item -LiteralPath $key).GetValue('')
        if ($existing -ne $file) { throw "Host belongs to another installation: $existing" }
        if ($PSCmdlet.ShouldProcess($key, 'Unregister this DLDM browser host')) {
            Remove-Item -LiteralPath $key -ErrorAction Stop
        }
    }
    return
}
if (!(Test-Path -LiteralPath $exe -PathType Leaf)) { throw 'Build dldm.exe first using scripts\Build.ps1.' }
if ((Test-Path -LiteralPath $key) -and (Get-Item -LiteralPath $key).GetValue('') -ne $file) {
    throw 'A different DLDM installation is registered. Unregister it first.'
}
$manifest = [ordered]@{
    name = $hostName
    description = 'Direct Link Download Manager (DLDM) native download bridge'
    path = $exe
    type = 'stdio'
    allowed_origins = @('chrome-extension://joklcacfcndbkoimedhlknndiochioog/')
}
if ($PSCmdlet.ShouldProcess($key, "Register DLDM for this user at $exe")) {
    [IO.File]::WriteAllText($file, ($manifest | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
    if (!(Test-Path -LiteralPath $key)) { New-Item -Path $key -Force | Out-Null }
    Set-Item -LiteralPath $key -Value $file
    Write-Host "Registered $Browser. Load unpacked extension from $root\extensions\chromium"
}
