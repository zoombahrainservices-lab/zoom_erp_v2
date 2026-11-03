$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $PSScriptRoot
$EnvFile = Join-Path $Root '.env'
if (-not (Test-Path -LiteralPath $EnvFile)) {
    throw "Missing $EnvFile. Run .\scripts\Initialize-LocalConfig.ps1 first."
}

function New-HexSecret {
    $bytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($bytes)
    } finally {
        $rng.Dispose()
    }
    $builder = [System.Text.StringBuilder]::new($bytes.Length * 2)
    foreach ($byte in $bytes) {
        [void]$builder.Append($byte.ToString('x2'))
    }
    $builder.ToString()
}

function Read-DotEnv([string]$Path) {
    $map = @{}
    foreach ($line in Get-Content -LiteralPath $Path) {
        $trimmed = $line.Trim()
        if ($trimmed.Length -eq 0 -or $trimmed.StartsWith('#')) {
            continue
        }
        $separator = $trimmed.IndexOf('=')
        if ($separator -lt 1) {
            continue
        }
        $map[$trimmed.Substring(0, $separator).Trim()] = $trimmed.Substring($separator + 1).Trim()
    }
    $map
}

function Add-MigratorCredentials([string]$Path) {
    $map = Read-DotEnv $Path
    if ($map.ContainsKey('DATABASE_MIGRATOR_PASSWORD') -and $map['DATABASE_MIGRATOR_PASSWORD']) {
        return
    }
    $password = New-HexSecret
    $suffix = @"

POSTGRES_MIGRATOR_USER=zoom_migrator
POSTGRES_MIGRATOR_PASSWORD=$password
DATABASE_MIGRATOR_USER=zoom_migrator
DATABASE_MIGRATOR_PASSWORD=$password
"@
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::AppendAllText($Path, $suffix.Replace("`r`n", "`n"), $utf8)
    Write-Output 'Added migration credentials to .env. The password was not printed.'
}

function Invoke-AdminSql([string]$Database, [string]$Sql, [string]$Secret) {
    $output = $Sql | docker exec -i -e "PGDATABASE=$Database" zoom-accounting-postgres sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" psql -v ON_ERROR_STOP=1 -q -U "$POSTGRES_USER" -d "$PGDATABASE"' | Out-String
    $leaked = $Secret -and $output.Contains($Secret)
    if ($leaked) {
        throw "PostgreSQL command output contained a secret and was discarded ($Database)."
    }
    if ($LASTEXITCODE -ne 0) {
        throw "PostgreSQL administration command failed for database ${Database}: $output"
    }
}

Add-MigratorCredentials $EnvFile
$map = Read-DotEnv $EnvFile
$migratorPassword = $map['DATABASE_MIGRATOR_PASSWORD']
if (-not $migratorPassword) {
    throw 'The migration password is missing from .env.'
}

$healthy = docker inspect --format '{{.State.Health.Status}}' zoom-accounting-postgres
if ($healthy -ne 'healthy') {
    throw "PostgreSQL is not healthy (status: $healthy). Start it with: docker compose up -d"
}

$roleSql = @"
\set migrator_password '$migratorPassword'
SELECT CASE WHEN EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'zoom_migrator') THEN 1 ELSE 0 END AS role_exists \gset
\if :role_exists
SELECT format('ALTER ROLE zoom_migrator WITH LOGIN PASSWORD %L NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS', :'migrator_password') \gexec
\else
SELECT format('CREATE ROLE zoom_migrator WITH LOGIN PASSWORD %L NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS', :'migrator_password') \gexec
\endif
SELECT CASE WHEN EXISTS (SELECT 1 FROM pg_database WHERE datname = 'zoom_accounting_test') THEN 1 ELSE 0 END AS db_exists \gset
\if :db_exists
\else
CREATE DATABASE zoom_accounting_test;
\endif
GRANT CONNECT ON DATABASE zoom_accounting TO zoom_migrator;
GRANT CONNECT ON DATABASE zoom_accounting_test TO zoom_migrator;
GRANT CONNECT ON DATABASE zoom_accounting TO zoom_app;
GRANT CONNECT ON DATABASE zoom_accounting_test TO zoom_app;
REVOKE ALL ON DATABASE zoom_accounting FROM PUBLIC;
REVOKE ALL ON DATABASE zoom_accounting_test FROM PUBLIC;
"@
Invoke-AdminSql 'zoom_accounting' $roleSql $migratorPassword

$schemaSql = @'
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
REVOKE CREATE ON SCHEMA public FROM zoom_app;
GRANT USAGE ON SCHEMA public TO zoom_app;
GRANT USAGE, CREATE ON SCHEMA public TO zoom_migrator;
'@
Invoke-AdminSql 'zoom_accounting' $schemaSql $migratorPassword
Invoke-AdminSql 'zoom_accounting_test' $schemaSql $migratorPassword

$previousPreference = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$logs = docker logs zoom-accounting-postgres 2>&1 | Out-String
$ErrorActionPreference = $previousPreference
if ($logs.Contains($migratorPassword)) {
    throw 'PostgreSQL logs contain the migration password.'
}
Write-Output 'Migration role is ready. PostgreSQL logs do not contain the migration password.'

. (Join-Path $PSScriptRoot 'Import-ToolPath.ps1')
Update-ZoomToolPath
. (Join-Path $PSScriptRoot 'Import-BackendEnv.ps1')

function Invoke-Migrate([string]$DatabaseName) {
    Import-ZoomMigratorEnv -EnvFile $EnvFile
    $env:DATABASE_NAME = $DatabaseName
    $cargoExe = Join-Path $env:USERPROFILE '.cargo\bin\cargo.exe'
    & $cargoExe run --quiet --manifest-path (Join-Path $Root 'backend\Cargo.toml') --bin zoom-accounting-admin -- migrate
    if ($LASTEXITCODE -ne 0) {
        throw "Migration failed for $DatabaseName."
    }
    Write-Output "Applied migrations to $DatabaseName."
}

Invoke-Migrate 'zoom_accounting'
Invoke-Migrate 'zoom_accounting_test'
Write-Output 'Migrations applied. Existing database data was kept.'
