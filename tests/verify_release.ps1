# Integrity regressions on throwaway copies. No executable is started.
[CmdletBinding()]
param(
    [string]$Folder = "$PSScriptRoot\..\release",
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F]{64}$')][string]$CertificateSha256
)
$ErrorActionPreference = 'Stop'
$verify = "$PSScriptRoot\..\scripts\Verify-Release.ps1"
. "$PSScriptRoot\..\scripts\Signing.ps1"
Initialize-DldmVerification
& $verify -Folder $Folder -CertificateSha256 $CertificateSha256
$Folder = (Get-Item -LiteralPath $Folder).FullName
$rows = [IO.File]::ReadAllLines((Join-Path $Folder 'SHA256SUMS.txt'))
$exe = $rows[0].Substring(66)
$zip = $rows[1].Substring(66)
if ($exe -cnotmatch '^DLDM-[0-9]+\.[0-9]+\.[0-9]+-Setup-x64\.exe$' -or
    $zip -cnotmatch '^DLDM-[0-9]+\.[0-9]+\.[0-9]+-Portable-x64\.zip$') { throw 'Unexpected files' }
$names = @($exe,$zip,'DLDM-Test.cer','SHA256SUMS.txt','SHA256SUMS.txt.p7s')
$work = Join-Path ([IO.Path]::GetTempPath()) ('DLDM-negative-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $work)
try {
    foreach ($name in $names) {
        [IO.File]::Copy((Join-Path $Folder $name),(Join-Path $work $name),$false)
    }
    foreach ($name in $names) {
        $file = Join-Path $work $name
        $offset = if ($name -eq $exe) { 4096 } elseif ($name -eq 'SHA256SUMS.txt.p7s') {
            (Get-Item -LiteralPath $file).Length-1
        } else { 10 }
        $stream = [IO.File]::Open($file,'Open','ReadWrite','None')
        try {
            $stream.Position = $offset
            $original = $stream.ReadByte()
            if ($original -lt 0) { throw 'Missing sample byte' }
            $stream.Position = $offset
            $stream.WriteByte([byte]($original -bxor 1))
        } finally { $stream.Dispose() }
        $rejected = $false
        try { & $verify -Folder $work -CertificateSha256 $CertificateSha256 }
        catch { $rejected = $true }
        if (!$rejected) { throw "Altered file accepted: $name" }
        if ($name -eq $exe) {
            $status = '{0:X8}' -f [Dldm.ReleaseTrust]::Check($file)
            if ($status -ne '80096010') { throw "Expected TRUST_E_BAD_DIGEST, got $status" }
        }
        Write-Host "PASS: rejected altered $name"
        [IO.File]::Copy((Join-Path $Folder $name),$file,$true)
    }
    & $verify -Folder $work -CertificateSha256 $CertificateSha256
} finally {
    foreach ($name in $names) { [IO.File]::Delete((Join-Path $work $name)) }
    [IO.Directory]::Delete($work,$false)
}
