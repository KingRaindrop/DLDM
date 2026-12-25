# Offline verification with an independently supplied certificate pin.
# Neither imports the certificate nor changes how Windows trusts the signer.
[CmdletBinding()]
param(
    [string]$Folder = "$PSScriptRoot\..\release",
    [Parameter(Mandatory)][ValidatePattern('^[a-fA-F0-9]{64}$')][string]$CertificateSha256
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Signing.ps1"
Initialize-DldmVerification
Add-Type -AssemblyName System.IO.Compression.FileSystem
$Folder = (Get-Item -LiteralPath $Folder).FullName
$der = Join-Path $Folder 'DLDM-Test.cer'
if ((Get-FileHash -LiteralPath $der -Algorithm SHA256).Hash -ne $CertificateSha256) {
    throw 'Public certificate does not match the supplied SHA-256 pin.'
}
$cert = [Security.Cryptography.X509Certificates.X509Certificate2]::new($der)
if ((Get-DldmCertificatePin $cert) -ne $CertificateSha256) { throw 'Invalid signing certificate.' }
$manifest = Join-Path $Folder 'SHA256SUMS.txt'
$bytes = [IO.File]::ReadAllBytes($manifest)
$content = [Security.Cryptography.Pkcs.ContentInfo]::new($bytes)
$cms = [Security.Cryptography.Pkcs.SignedCms]::new($content,$true)
$cms.Decode([IO.File]::ReadAllBytes("$manifest.p7s"))
# Verify mathematical integrity here. The external pin supplies identity,
# not the fact that a public certificate is bundled alongside the files.
if ($cms.SignerInfos.Count -ne 1 -or !$cms.SignerInfos[0].Certificate -or
    (Get-DldmCertificatePin $cms.SignerInfos[0].Certificate) -ne $CertificateSha256 -or
    $cms.SignerInfos[0].DigestAlgorithm.Value -ne '2.16.840.1.101.3.4.2.1') {
    throw 'Unexpected checksum signer or digest algorithm.'
}
$cms.CheckSignature($true)
$rows = [Text.Encoding]::ASCII.GetString($bytes).TrimEnd([char[]]"`r`n") -split '\r?\n'
if ($rows.Count -ne 2 -or $rows[0] -cnotmatch '^[0-9a-f]{64}  DLDM-([0-9]+\.[0-9]+\.[0-9]+)-Setup-x64\.exe$') {
    throw 'Unexpected signed checksum format.'
}
$version = $Matches[1]
$names = @("DLDM-$version-Setup-x64.exe", "DLDM-$version-Portable-x64.zip")
for ($i = 0; $i -lt $names.Count; $i++) {
    $path = Join-Path $Folder $names[$i]
    $digest = (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash.ToLowerInvariant()
    if ($rows[$i] -cne "$digest  $($names[$i])") { throw "Checksum mismatch: $path" }
}
Assert-DldmPe (Join-Path $Folder $names[0]) $cert
$test = Join-Path ([IO.Path]::GetTempPath()) ('DLDM-verify-' + [Guid]::NewGuid().ToString('N'))
$zip = [IO.Compression.ZipFile]::OpenRead((Join-Path $Folder $names[1]))
try {
    [void](New-Item -ItemType Directory -Path $test)
    try {
        foreach ($name in 'DldmDesktop.exe','DldmTray.exe','dldm.exe') {
            $entry = @($zip.Entries | Where-Object { $_.FullName -eq $name })
            if ($entry.Count -ne 1 -or $entry[0].FullName -cne $name) { throw "Bad ZIP member: $name" }
            $file = Join-Path $test $name
            try {
                [IO.Compression.ZipFileExtensions]::ExtractToFile($entry[0],$file)
                Assert-DldmPe $file $cert
            } finally { [IO.File]::Delete($file) }
        }
    } finally { [IO.Directory]::Delete($test,$false) }
} finally { $zip.Dispose() }
Write-Host "Verified both DLDM $version packages and signed checksums. Pinned test signer only, no public trust asserted."
