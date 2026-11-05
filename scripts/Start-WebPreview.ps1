$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'Import-ToolPath.ps1')
Update-ZoomToolPath
$flutterBin = Join-Path $env:USERPROFILE 'Develop\flutter\bin'
if (Test-Path -LiteralPath (Join-Path $flutterBin 'flutter.bat')) {
    $env:Path = "$flutterBin;$env:Path"
}
$build = Join-Path $Root 'desktop\build\web\index.html'
if (-not (Test-Path -LiteralPath $build)) {
    throw 'Missing desktop\build\web. Run .\scripts\Build-Web.ps1 first.'
}
$health = Invoke-RestMethod -Uri 'http://127.0.0.1:8080/health' -TimeoutSec 10
if ($health.environment -eq 'demonstration') {
    throw 'Refusing to start. http://127.0.0.1:8080 is not the company API.'
}
$pidFile = Join-Path $env:LOCALAPPDATA 'ZoomAccounting\web-preview.pid'
New-Item -ItemType Directory -Force -Path (Split-Path $pidFile) | Out-Null
$dart = Join-Path $flutterBin 'dart.bat'
if (-not (Test-Path -LiteralPath $dart)) {
    $dart = (Get-Command dart.bat -ErrorAction Stop).Source
}
$process = Start-Process -FilePath $dart -ArgumentList @(
    'run',
    (Join-Path $Root 'scripts\preview_proxy.dart'),
    (Join-Path $Root 'desktop\build\web'),
    'http://127.0.0.1:8080'
) -WorkingDirectory $Root -WindowStyle Hidden -PassThru -RedirectStandardOutput (Join-Path $env:LOCALAPPDATA 'ZoomAccounting\web-preview.out.log') -RedirectStandardError (Join-Path $env:LOCALAPPDATA 'ZoomAccounting\web-preview.err.log')
Set-Content -LiteralPath $pidFile -Value $process.Id -Encoding ascii
Write-Output "Company books are available at http://127.0.0.1:8090 (process $($process.Id))."
Write-Output 'The browser uses the same API and database as the Windows application. PostgreSQL is not published.'
