$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $PSScriptRoot
$EnvFile = Join-Path $Root '.env.demo'
. (Join-Path $PSScriptRoot 'Demo-Guard.ps1')
Assert-ZoomDemoConfiguration $EnvFile | Out-Null

. (Join-Path $PSScriptRoot 'Import-ToolPath.ps1')
Update-ZoomToolPath
. (Join-Path $PSScriptRoot 'Import-BackendEnv.ps1')
Import-ZoomBackendEnv -EnvFile $EnvFile

if ($env:DATABASE_NAME -ne 'zoom_accounting_demo' -or $env:BACKEND_BIND -ne '127.0.0.1:8082') {
    throw 'Refusing to start. The process is not aimed at the demonstration database on 127.0.0.1:8082.'
}
if ($env:DEMO_ENVIRONMENT -ne 'demonstration') {
    throw 'Refusing to start without DEMO_ENVIRONMENT=demonstration.'
}

foreach ($name in @(
    'DATABASE_MIGRATOR_USER',
    'DATABASE_MIGRATOR_PASSWORD',
    'POSTGRES_MIGRATOR_USER',
    'POSTGRES_MIGRATOR_PASSWORD',
    'POSTGRES_ADMIN_PASSWORD'
)) {
    Remove-Item -Path "Env:$name" -ErrorAction SilentlyContinue
}

$cargoExe = Join-Path $env:USERPROFILE '.cargo\bin\cargo.exe'
Set-Location (Join-Path $Root 'backend')
Write-Output 'Starting the demonstration API on 127.0.0.1:8082. Stop it with Ctrl+C. The business API port 8080 is not used.'
& $cargoExe run --bin zoom-accounting-backend
exit $LASTEXITCODE
