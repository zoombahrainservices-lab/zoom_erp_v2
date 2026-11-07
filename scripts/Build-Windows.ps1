$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'Import-ToolPath.ps1')
Update-ZoomToolPath
. (Join-Path $PSScriptRoot 'Get-ClientBuild.ps1')
$flutterBin = Join-Path $env:USERPROFILE 'Develop\flutter\bin'
if (Test-Path -LiteralPath (Join-Path $flutterBin 'flutter.bat')) {
    $env:Path = "$flutterBin;$env:Path"
}

$release = Join-Path $Root 'desktop\build\windows\x64\runner\Release'
$exe = Join-Path $release 'zoom_accounting.exe'
$open = @(Get-Process -Name zoom_accounting -ErrorAction SilentlyContinue |
    Where-Object { $_.Path -and $_.Path -ieq $exe })
if ($open.Count -gt 0) {
    Write-Output "Zoom Accounting is open from $release (process $($open[0].Id)). Close the window, then build again. This script does not close it."
    exit 1
}

$recordPath = Join-Path $Root 'desktop\build\client-build.json'
if (Test-Path -LiteralPath $recordPath) {
    $saved = Get-Content -LiteralPath $recordPath -Raw | ConvertFrom-Json
    $build = [pscustomobject]@{ Id = [string]$saved.Id; BuiltAt = [string]$saved.BuiltAt }
} else {
    $build = Get-ZoomClientBuild -Platform windows
}
Set-Location (Join-Path $Root 'desktop')
flutter build windows --release "--dart-define=ZOOM_CLIENT_BUILD=$($build.Id)" "--dart-define=ZOOM_CLIENT_BUILT_AT=$($build.BuiltAt)"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
Write-Output "Built $exe as $($build.Id)."
exit 0
