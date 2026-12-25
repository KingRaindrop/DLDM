[CmdletBinding()]
param([string]$MinGW, [switch]$SchedulerOnly)
$ErrorActionPreference='Stop'
. "$PSScriptRoot\Toolchain.ps1"
$MinGW = Resolve-DldmMinGW $MinGW
$previous = $env:PATH
Push-Location -LiteralPath (Split-Path -Parent $PSScriptRoot)
try {
    $env:PATH = "$MinGW\bin;$previous"
    New-Item -ItemType Directory -Path build -Force | Out-Null
    & "$MinGW\bin\g++.exe" -std=c++17 -Wall -Wextra -Wpedantic -O2 -static src/core/scheduler.cpp tests/scheduler.cpp -o build/scheduler-test.exe
    if ($LASTEXITCODE) { throw 'Building scheduler tests failed' }
    & .\build\scheduler-test.exe
    if ($LASTEXITCODE) { throw 'Scheduler tests failed' }
    if (!$SchedulerOnly) {
        if (!(Test-Path -LiteralPath .\build\dldm.exe)) { throw 'Build the CLI with scripts\Build.ps1 first.' }
        & "$PSScriptRoot\Build-Curl.ps1" -MinGW $MinGW
        foreach ($suite in @('tests/network/run.py','tests/integration.py','tests/adaptive.py','tests/proxy.py','tests/history.py')) {
            & python $suite
            if ($LASTEXITCODE) { throw "Failed: $suite" }
        }
    }
} finally {
    Pop-Location
    $env:PATH=$previous
}
