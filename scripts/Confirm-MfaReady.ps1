# Runs the MFA test against zoom_accounting_test only. On success it records
# that verification. It does not start the external connector and does not
# post into the business books.
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'Import-ToolPath.ps1')
Update-ZoomToolPath
. (Join-Path $PSScriptRoot 'Import-BackendEnv.ps1')
Import-ZoomBackendEnv -EnvFile (Join-Path $Root '.env')
Import-ZoomMigratorEnv -EnvFile (Join-Path $Root '.env')
if ($env:DATABASE_NAME -eq 'zoom_accounting_test') {
    throw 'Refusing to run. The saved database name is already the test database.'
}
$env:DATABASE_NAME = 'zoom_accounting_test'

$cargo = Join-Path $env:USERPROFILE '.cargo\bin\cargo.exe'
Push-Location (Join-Path $Root 'backend')
try {
    & $cargo test --test mfa -- --ignored --test-threads=1
    if ($LASTEXITCODE -ne 0) {
        exit $LASTEXITCODE
    }
} finally {
    Pop-Location
}

$markerDir = Join-Path $env:LOCALAPPDATA 'ZoomAccounting\server'
New-Item -ItemType Directory -Force -Path $markerDir | Out-Null
@(
    'verified=remote_sign_in_requires_a_confirmed_authenticator'
    "database=zoom_accounting_test"
    "at=$((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))"
) | Set-Content -LiteralPath (Join-Path $markerDir 'mfa-verified.txt') -Encoding ascii
Write-Output 'MFA verification passed on zoom_accounting_test. The external connector was not started.'
