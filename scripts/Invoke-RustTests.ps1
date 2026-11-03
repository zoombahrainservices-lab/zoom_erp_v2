$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Import-ToolPath.ps1')
Update-ZoomToolPath

$Root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'Import-BackendEnv.ps1')
Import-ZoomBackendEnv -EnvFile (Join-Path $Root '.env')
Import-ZoomMigratorEnv -EnvFile (Join-Path $Root '.env')
$env:DATABASE_NAME = 'zoom_accounting_test'

$cargoExe = Join-Path $env:USERPROFILE '.cargo\bin\cargo.exe'
Set-Location (Join-Path $Root 'backend')

& $cargoExe fmt --check
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
& $cargoExe clippy --all-targets -- -D warnings
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
& $cargoExe test
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
& $cargoExe test -- --ignored
exit $LASTEXITCODE
