[CmdletBinding()]
param([string]$MinGW)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Toolchain.ps1"
$MinGW = Resolve-DldmMinGW $MinGW
$root = Split-Path -Parent $PSScriptRoot
$build = Join-Path $root 'build'
$release = 'curl-8.24.0'
$sha256 = 'FC2186817A3966CC99567DA5D7284BCD5ED0538D654A634F666EBEEEEBE4B174'
$source = Join-Path $build $release
$output = Join-Path $build 'curl-static'
$archive = "$source.tar.xz"
$library = Join-Path $output 'lib\libcurl.a'
$header = Join-Path $source 'include\curl\curl.h'

# The static archive and headers are the only inputs needed by the engine.
# Once cached, building DLDM doesn't require downloads, CMake or Ninja.
if ((Test-Path -LiteralPath $header -PathType Leaf) -and
    (Test-Path -LiteralPath $library -PathType Leaf) -and
    (Get-Item -LiteralPath $library).Length -gt 0) { return }

[void][IO.Directory]::CreateDirectory($build)
$package = $archive
if (!(Test-Path -LiteralPath $archive -PathType Leaf)) {
    $package = "$archive.part"
    Invoke-WebRequest -UseBasicParsing -Uri "https://curl.se/download/$release.tar.xz" -OutFile $package
}
if ((Get-FileHash -Algorithm SHA256 -LiteralPath $package).Hash -ne $sha256) {
    throw "SHA-256 mismatch for $package. Refusing to unpack curl."
}
if ($package -ne $archive) { Move-Item -LiteralPath $package -Destination $archive }
& tar.exe -xf $archive -C $build
if ($LASTEXITCODE -or !(Test-Path -LiteralPath $header)) { throw 'Extracting curl failed.' }

$previous = $env:PATH
try {
    $env:PATH = "$MinGW\bin;$previous"
    if (!(Get-Command cmake.exe -CommandType Application -ErrorAction SilentlyContinue) -or
        !(Get-Command ninja.exe -CommandType Application -ErrorAction SilentlyContinue)) {
        $vs = Get-DldmVisualStudio
        if (!$vs) { throw 'Add CMake and Ninja to PATH or install the Visual Studio C++ CMake tools.' }
        $tools = Join-Path $vs 'Common7\IDE\CommonExtensions\Microsoft\CMake'
        $env:PATH += ";$tools\CMake\bin;$tools\Ninja"
    }
    $options = @(
        '-DCMAKE_C_COMPILER=gcc', '-DCMAKE_BUILD_TYPE=Release',
        '-DBUILD_SHARED_LIBS=OFF', '-DBUILD_STATIC_LIBS=ON',
        '-DBUILD_CURL_EXE=OFF', '-DBUILD_TESTING=OFF', '-DBUILD_EXAMPLES=OFF',
        '-DBUILD_LIBCURL_DOCS=OFF', '-DBUILD_MISC_DOCS=OFF', '-DENABLE_CURL_MANUAL=OFF',
        '-DCURL_USE_SCHANNEL=ON', '-DCURL_USE_OPENSSL=OFF', '-DCURL_USE_LIBPSL=OFF',
        '-DCURL_USE_LIBSSH2=OFF', '-DCURL_ZLIB=OFF', '-DCURL_BROTLI=OFF',
        '-DCURL_ZSTD=OFF', '-DUSE_NGHTTP2=OFF', '-DCURL_DISABLE_LDAP=ON',
        '-DUSE_WIN32_IDN=ON', '-DCURL_TARGET_WINDOWS_VERSION=0x0A00',
        '-DCURL_DISABLE_COOKIES=ON', '-DCURL_DISABLE_NETRC=ON',
        '-DCURL_DISABLE_HSTS=ON', '-DCURL_DISABLE_ALTSVC=ON'
    )
    & cmake.exe -S $source -B $output -G Ninja @options
    if ($LASTEXITCODE) { throw 'Configuring static libcurl failed.' }
    & cmake.exe --build $output --target libcurl_static --parallel 6
    if ($LASTEXITCODE -or !(Test-Path -LiteralPath $library)) { throw 'Building static libcurl failed.' }
} finally {
    $env:PATH = $previous
}
