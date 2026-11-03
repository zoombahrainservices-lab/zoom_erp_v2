$ErrorActionPreference = 'Stop'

foreach ($arg in $args) {
    if ($arg -eq '--password' -or $arg.StartsWith('--password=')) {
        Write-Output 'Passwords cannot be supplied as command arguments.'
        exit 2
    }
}

. (Join-Path $PSScriptRoot 'Import-ToolPath.ps1')
Update-ZoomToolPath

$Root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'Import-BackendEnv.ps1')
Import-ZoomMigratorEnv -EnvFile (Join-Path $Root '.env')

$cargoExe = Join-Path $env:USERPROFILE '.cargo\bin\cargo.exe'
& $cargoExe run --quiet --manifest-path (Join-Path $Root 'backend\Cargo.toml') --bin zoom-accounting-admin -- @args
exit $LASTEXITCODE
