# Read the exact allowlist shared by the Windows build and installer tests.
function Get-DldmPackageFiles([ValidateSet(1,2)][int]$Layout = 2) {
    $manifest = Join-Path $PSScriptRoot '..\installer\package-files.txt'
    $members = @{ payload = @(); runtime = @(); portable = @() }
    $seen = @{}
    foreach ($line in [IO.File]::ReadAllLines($manifest)) {
        if (!$line -or $line.StartsWith('#')) { continue }
        if ($line -cnotmatch '^([12]) (payload|runtime|portable) ([a-zA-Z0-9_][a-zA-Z0-9_.-]*(?:/[a-zA-Z0-9_][a-zA-Z0-9_.-]*)*)$') {
            throw "Invalid package manifest entry: $line"
        }
        $name = $Matches[3].Replace('/', '\')
        if ($seen.ContainsKey($name)) { throw "Duplicate package manifest entry: $name" }
        $seen.Add($name, $true)
        if ([int]$Matches[1] -le $Layout) { $members[$Matches[2]] += $name }
    }
    if (!$members.payload.Count -or !$members.runtime.Count -or
        $members.portable.Count -ne 1 -or $members.portable[0] -cne 'DLDM.portable') {
        throw 'Incomplete package manifest'
    }
    return $members
}
