$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Import-ToolPath.ps1')
Update-ZoomToolPath

$Root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'Import-BackendEnv.ps1')
Import-ZoomBackendEnv -EnvFile (Join-Path $Root '.env')

foreach ($name in @(
    'DATABASE_MIGRATOR_USER',
    'DATABASE_MIGRATOR_PASSWORD',
    'POSTGRES_MIGRATOR_USER',
    'POSTGRES_MIGRATOR_PASSWORD'
)) {
    Remove-Item -Path "Env:$name" -ErrorAction SilentlyContinue
}

$cargoExe = Join-Path $env:USERPROFILE '.cargo\bin\cargo.exe'
Set-Location (Join-Path $Root 'backend')
& $cargoExe run --bin zoom-accounting-backend
exit $LASTEXITCODE
