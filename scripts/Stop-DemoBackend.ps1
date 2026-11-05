$ErrorActionPreference = 'Stop'

function Get-ListenerPid {
    param([int]$Port)
    $rows = netstat -ano | Select-String -Pattern ":$Port\s+.*LISTENING\s+(\d+)\s*$"
    $ids = @()
    foreach ($row in $rows) {
        $ids += [int]$row.Matches[0].Groups[1].Value
    }
    $ids | Select-Object -Unique
}

$listeners = @(Get-ListenerPid 8082)
if ($listeners.Count -eq 0) {
    Write-Output 'No process is listening on 127.0.0.1:8082.'
    exit 0
}

foreach ($processId in $listeners) {
    $process = Get-CimInstance Win32_Process -Filter "ProcessId = $processId"
    $command = $process.CommandLine
    if ($command -notlike '*zoom-accounting-backend*') {
        throw "Port 8082 is used by process $processId, which is not the demonstration API. It was not stopped."
    }
    Stop-Process -Id $processId -Force
    Write-Output "Stopped demonstration API process $processId."
}

$business = @(Get-ListenerPid 8080)
if ($business.Count -gt 0) {
    Write-Output 'The process on port 8080 was left running.'
}
