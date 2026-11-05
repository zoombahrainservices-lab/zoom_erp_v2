$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $PSScriptRoot
$EnvFile = Join-Path $Root '.env.demo'
. (Join-Path $PSScriptRoot 'Demo-Guard.ps1')
$map = Assert-ZoomDemoConfiguration $EnvFile

$docker = Get-Command docker -ErrorAction SilentlyContinue
if (-not $docker) {
    throw 'docker was not found. Start Docker Desktop, then run this script again.'
}

$previous = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$inspect = docker inspect --format '{{.State.Health.Status}}' zoom-accounting-postgres 2>&1 | Out-String
$ErrorActionPreference = $previous
if ($inspect.Trim() -ne 'healthy') {
    Write-Output 'Starting the existing local PostgreSQL container. This does not delete the business volume.'
    docker compose -f (Join-Path $Root 'compose.yaml') up -d
    if ($LASTEXITCODE -ne 0) {
        throw 'PostgreSQL did not start. The demonstration database was not created.'
    }
    $deadline = (Get-Date).AddMinutes(2)
    do {
        Start-Sleep -Seconds 3
        $ErrorActionPreference = 'Continue'
        $inspect = docker inspect --format '{{.State.Health.Status}}' zoom-accounting-postgres 2>&1 | Out-String
        $ErrorActionPreference = 'Stop'
    } while ($inspect.Trim() -ne 'healthy' -and (Get-Date) -lt $deadline)
    if ($inspect.Trim() -ne 'healthy') {
        throw 'PostgreSQL is not healthy. The demonstration database was not created.'
    }
}

function Invoke-DemoAdminSql {
    param([string]$Database, [string]$Sql, [string]$Secret)
    $output = $Sql | docker exec -i -e "PGDATABASE=$Database" zoom-accounting-postgres sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" psql -v ON_ERROR_STOP=1 -q -U "$POSTGRES_USER" -d "$PGDATABASE"' | Out-String
    if ($Secret -and $output.Contains($Secret)) {
        throw 'PostgreSQL command output contained a secret and was discarded.'
    }
    if ($LASTEXITCODE -ne 0) {
        throw "PostgreSQL administration command failed for ${Database}."
    }
}

$createSql = @'
SELECT CASE WHEN EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'zoom_migrator') THEN 1 ELSE 0 END AS migrator_exists \gset
\if :migrator_exists
\else
\echo Missing zoom_migrator
\quit 2
\endif
SELECT CASE WHEN EXISTS (SELECT 1 FROM pg_database WHERE datname = 'zoom_accounting_demo') THEN 1 ELSE 0 END AS db_exists \gset
\if :db_exists
\else
CREATE DATABASE zoom_accounting_demo;
\endif
GRANT CONNECT ON DATABASE zoom_accounting_demo TO zoom_migrator;
GRANT CONNECT ON DATABASE zoom_accounting_demo TO zoom_app;
REVOKE ALL ON DATABASE zoom_accounting_demo FROM PUBLIC;
'@
Invoke-DemoAdminSql 'postgres' $createSql ''

$schemaSql = @'
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
REVOKE CREATE ON SCHEMA public FROM zoom_app;
GRANT USAGE ON SCHEMA public TO zoom_app;
GRANT USAGE, CREATE ON SCHEMA public TO zoom_migrator;
'@
Invoke-DemoAdminSql 'zoom_accounting_demo' $schemaSql ''

$cryptoSql = @'
CREATE SCHEMA IF NOT EXISTS app_private AUTHORIZATION zoom_migrator;
DO $$
DECLARE
    installed text;
BEGIN
    SELECT n.nspname INTO installed
    FROM pg_extension AS e
    JOIN pg_namespace AS n ON n.oid = e.extnamespace
    WHERE e.extname = 'pgcrypto';
    IF installed IS NULL THEN
        CREATE EXTENSION pgcrypto WITH SCHEMA app_private;
    ELSIF installed <> 'app_private' THEN
        ALTER EXTENSION pgcrypto SET SCHEMA app_private;
    END IF;
END $$;
GRANT USAGE ON SCHEMA app_private TO zoom_migrator;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA app_private TO zoom_migrator;
'@
Invoke-DemoAdminSql 'zoom_accounting_demo' $cryptoSql ''

. (Join-Path $PSScriptRoot 'Import-ToolPath.ps1')
Update-ZoomToolPath
. (Join-Path $PSScriptRoot 'Import-BackendEnv.ps1')
Import-ZoomMigratorEnv -EnvFile $EnvFile
if ($env:DATABASE_NAME -ne 'zoom_accounting_demo') {
    throw 'Refusing to migrate because DATABASE_NAME is not zoom_accounting_demo.'
}
$cargoExe = Join-Path $env:USERPROFILE '.cargo\bin\cargo.exe'
& $cargoExe run --quiet --manifest-path (Join-Path $Root 'backend\Cargo.toml') --bin zoom-accounting-admin -- migrate
if ($LASTEXITCODE -ne 0) {
    throw 'Migration failed for zoom_accounting_demo. The business database was not a target of this command.'
}

$sessionKey = $map['SESSION_MAC_KEY']
$keySql = @"
\set session_mac_key '$sessionKey'
SELECT app_private.install_session_mac_key(decode(:'session_mac_key', 'hex'));
"@
Invoke-DemoAdminSql 'zoom_accounting_demo' $keySql $sessionKey

$ErrorActionPreference = 'Continue'
$logs = docker logs zoom-accounting-postgres 2>&1 | Out-String
$ErrorActionPreference = 'Stop'
if ($logs.Contains($sessionKey) -or $logs.Contains($map['DATABASE_PASSWORD']) -or $logs.Contains($map['DATABASE_MIGRATOR_PASSWORD'])) {
    throw 'PostgreSQL logs contain a demonstration secret.'
}

Write-Output 'Prepared zoom_accounting_demo. The business database zoom_accounting was not migrated or copied.'
Write-Output 'Demonstration attachments are configured outside the business attachment directory.'
