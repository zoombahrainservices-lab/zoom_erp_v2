$ErrorActionPreference = 'Stop'
$pidFile = Join-Path $env:LOCALAPPDATA 'ZoomAccounting\web-preview.pid'
if (-not (Test-Path -LiteralPath $pidFile)) {
    Write-Output 'No demonstration preview process file was found.'
    exit 0
}
$processId = [int](Get-Content -LiteralPath $pidFile | Select-Object -First 1)
$process = Get-CimInstance Win32_Process -Filter "ProcessId = $processId" -ErrorAction SilentlyContinue
if ($process -and $process.CommandLine -like '*preview_proxy.dart*') {
    Stop-Process -Id $processId -Force
    Write-Output "Stopped demonstration preview process $processId."
} elseif ($process) {
    throw "Process $processId is not the demonstration preview. It was not stopped."
} else {
    Write-Output 'The demonstration preview process was already stopped.'
}
Remove-Item -LiteralPath $pidFile -Force
