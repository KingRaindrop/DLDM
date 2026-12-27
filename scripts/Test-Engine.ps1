[CmdletBinding()]
param([string]$MinGW, [switch]$SchedulerOnly, [string]$SQLiteInclude)
$ErrorActionPreference='Stop'
. "$PSScriptRoot\Toolchain.ps1"
$MinGW = Resolve-DldmMinGW $MinGW
if (!$SchedulerOnly) { $include = Resolve-DldmSQLiteInclude $MinGW $SQLiteInclude }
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
        & "$MinGW\bin\g++.exe" -std=c++17 -Wall -Wextra -Wpedantic -O2 -static -DUNICODE -D_UNICODE -D_WIN32_WINNT=0x0A00 -DNOMINMAX -idirafter $include tests/transfer_window.cpp -o build/transfer-window-test.exe
        if ($LASTEXITCODE) { throw 'Building verification window tests failed' }
        & .\build\transfer-window-test.exe
        if ($LASTEXITCODE) { throw 'Verification window tests failed' }
        & "$PSScriptRoot\Build-Curl.ps1" -MinGW $MinGW
        foreach ($suite in @('tests/network/run.py','tests/integration.py','tests/adaptive.py','tests/proxy.py',
                             'tests/probe_controls.py','tests/history.py','tests/queue_incremental.py',
                             'tests/clear_history.py','tests/queue_second.py','tests/queue_third.py',
                             'tests/queue_fourth.py','tests/queue_fifth.py',
                             'tests/queue_sixth.py','tests/queue_events.py',
                             'tests/transfer_recovery.py','tests/transfer_third.py',
                             'tests/transfer_fourth.py','tests/transfer_fifth.py',
                             'tests/transfer_sixth.py','tests/transfer_seventh.py',
                             'tests/worker_seventh.py','tests/queue_seventh.py',
                             'tests/download_defaults.py')) {
            & python $suite
            if ($LASTEXITCODE) { throw "Failed: $suite" }
        }
    }
} finally {
    Pop-Location
    $env:PATH=$previous
}
