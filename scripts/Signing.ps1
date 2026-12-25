# Sign only the three DLDM executables and the installer. No certificate
# imports, trust changes, exported private keys or online signing requests.
function Initialize-DldmVerification {
    if ($PSVersionTable.PSEdition -eq 'Desktop') {
        Add-Type -AssemblyName System.Security
    } else {
        Add-Type -AssemblyName System.Security.Cryptography.Pkcs
    }
    if ('Dldm.ReleaseTrust' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace Dldm {
  public static class ReleaseTrust {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct FileInfo {
      public UInt32 size;
      public IntPtr path, file, subject;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct TrustData {
      public UInt32 size;
      public IntPtr policy, sip;
      public UInt32 ui, revocation, choice;
      public IntPtr info;
      public UInt32 action;
      public IntPtr state, url;
      public UInt32 flags, context;
      public IntPtr signature;
    }
    [DllImport("wintrust.dll", ExactSpelling=true)]
    static extern UInt32 WinVerifyTrust(IntPtr handle,ref Guid action, ref TrustData data);
    public static UInt32 Check(string path) {
      Guid action = new Guid("00AAC56B-CD44-11D0-8CC2-00C04FC295EE");
      FileInfo f = new FileInfo();
      f.size = (uint)Marshal.SizeOf(typeof(FileInfo));
      TrustData d = new TrustData();
      d.size = (uint)Marshal.SizeOf(typeof(TrustData));
      d.ui = 2; d.choice = 1;
      d.flags = 0x1000; // WTD_CACHE_ONLY_URL_RETRIEVAL
      try {
        f.path = Marshal.StringToCoTaskMemUni(path);
        d.info = Marshal.AllocCoTaskMem((int)f.size);
        Marshal.StructureToPtr(f, d.info, false);
        return WinVerifyTrust(new IntPtr(-1),ref action,ref d);
      } finally {
        Marshal.FreeCoTaskMem(d.info);
        Marshal.FreeCoTaskMem(f.path);
      }
    }
  }
}
'@
}

function Get-DldmCertificatePin($Certificate) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash($Certificate.RawData)).Replace('-','') }
    finally { $sha.Dispose() }
}

function Get-DldmSignTool {
    $sdk = Join-Path ([Environment]::GetEnvironmentVariable('ProgramFiles(x86)')) 'Windows Kits\10\bin'
    $candidate = Get-ChildItem -LiteralPath $sdk -Directory | Where-Object { $_.Name -match '^10\.\d+\.\d+\.\d+$' } |
        Sort-Object { [version]$_.Name } -Descending | ForEach-Object { Join-Path $_.FullName 'x64\signtool.exe' } |
        Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if (!$candidate) { throw 'Windows SDK x64 SignTool is required.' }
    return $candidate
}

function Get-DldmCertificate([string]$Fingerprint) {
    if ($Fingerprint -notmatch '^[0-9a-fA-F]{40}$') { throw 'Provide a certificate-store thumbprint.' }
    $cert = Get-Item -LiteralPath "Cert:\CurrentUser\My\$Fingerprint" -CodeSigningCert -ErrorAction Stop
    if (!$cert -or !$cert.HasPrivateKey -or $cert.NotBefore -gt (Get-Date) -or $cert.NotAfter -lt (Get-Date)) {
        throw 'A current code-signing certificate with its private key is required.'
    }
    if ($cert.Subject -ne 'CN=DLDM Test Signing' -or $cert.Issuer -ne $cert.Subject) {
        throw 'The offline test signing switch is restricted to DLDM test certificates.'
    }
    return $cert
}

function Assert-DldmPe([string]$Path, $Certificate) {
    $trusted = [Dldm.ReleaseTrust]::Check($Path)
    # Explicitly distinguish a pinned test signer from system trust. Never
    # accept a digest failure or a generic verification error.
    $status = '{0:X8}' -f $trusted
    if ($status -notin '00000000','800B0109') {
        throw "Authenticode rejection 0x$status for $Path"
    }
    $auth = Get-AuthenticodeSignature -LiteralPath $Path
    if (!$auth.SignerCertificate -or
        $auth.SignerCertificate.Thumbprint -ne $Certificate.Thumbprint -or
        [Convert]::ToBase64String($auth.SignerCertificate.RawData) -cne [Convert]::ToBase64String($Certificate.RawData)) {
        throw "Signature belongs to a different publisher: $Path"
    }
    if ($status -eq '800B0109' -and $Certificate.Subject -ne $Certificate.Issuer) {
        throw "Unexpected untrusted chain: $Path"
    }
    Write-Host "Verified Authenticode digest and pinned signer ($status): $([IO.Path]::GetFileName($Path))"
}

function Protect-DldmPrograms($Stage, $Certificate, [string]$Tool) {
    foreach ($exe in @('DldmDesktop.exe','DldmTray.exe','dldm.exe')) {
        $path = Join-Path $Stage.Payload $exe
        & $Tool sign /q /s My /sha1 $Certificate.Thumbprint /fd SHA256 $path
        if ($LASTEXITCODE) { throw "Signing failed: $exe" }
        Assert-DldmPe $path $Certificate
    }
    $Stage.PayloadBytes = [long](($Stage.Files | ForEach-Object {
        (Get-Item -LiteralPath (Join-Path $Stage.Payload $_)).Length
    } | Measure-Object -Sum).Sum)
}

function Get-DldmInnoSigning($Tool,$Certificate) {
    # Inno expands $q and $f. Do not pass a password, key, or a shell command.
    '--define=DLDM_SIGNED=1'
    '--signtool=dldm=$q' + $Tool + '$q sign /q /s My /sha1 ' + $Certificate.Thumbprint + ' /fd SHA256 $f'
}

function Write-DldmSignature([string]$Folder, $Certificate) {
    $path = Join-Path $Folder 'SHA256SUMS.txt'
    $content = [Security.Cryptography.Pkcs.ContentInfo]::new([IO.File]::ReadAllBytes($path))
    $signed = [Security.Cryptography.Pkcs.SignedCms]::new($content,$true)
    $signer = [Security.Cryptography.Pkcs.CmsSigner]::new($Certificate)
    $signer.IncludeOption = [Security.Cryptography.X509Certificates.X509IncludeOption]::EndCertOnly
    $signer.DigestAlgorithm = [Security.Cryptography.Oid]::new('2.16.840.1.101.3.4.2.1')
    $signed.ComputeSignature($signer,$true)
    [IO.File]::WriteAllBytes("$path.p7s",$signed.Encode())
    [IO.File]::WriteAllBytes((Join-Path $Folder 'DLDM-Test.cer'),$Certificate.RawData)
}
