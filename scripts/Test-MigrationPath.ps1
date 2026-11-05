param(
    # A business backup to restore and upgrade. Defaults to the newest dump in backups\.
    [string]$Dump
)

$ErrorActionPreference = 'Stop'

# Installs every migration into an empty database and upgrades a restored backup, both with
# the normal runner (zoom-accounting-admin migrate), then compares their catalogs with the
# business database. The business database is only read. Only the two verification
# databases below are dropped and recreated.

$Root = Split-Path -Parent $PSScriptRoot
$EnvFile = Join-Path $Root '.env'
if (-not (Test-Path -LiteralPath $EnvFile)) {
    throw "Missing $EnvFile. Run .\scripts\Initialize-LocalConfig.ps1 first."
}

$map = @{}
foreach ($line in Get-Content -LiteralPath $EnvFile) {
    $trimmed = $line.Trim()
    if ($trimmed.Length -eq 0 -or $trimmed.StartsWith('#')) { continue }
    $separator = $trimmed.IndexOf('=')
    if ($separator -lt 1) { continue }
    $map[$trimmed.Substring(0, $separator).Trim()] = $trimmed.Substring($separator + 1).Trim()
}
$business = $map['POSTGRES_DB']
if ($business -ne 'zoom_accounting') {
    throw "Refusing to run because POSTGRES_DB is '$business', not zoom_accounting."
}

$fresh = 'zoom_accounting_fresh'
$upgrade = 'zoom_accounting_migrate_check'
$protected = @('zoom_accounting', 'zoom_accounting_test', 'zoom_accounting_demo', 'zoom_accounting_restore_verify', 'postgres')
foreach ($name in @($fresh, $upgrade)) {
    if ($protected -contains $name) { throw "Refusing to recreate $name." }
}

$health = docker inspect --format '{{.State.Health.Status}}' zoom-accounting-postgres
if ($LASTEXITCODE -ne 0 -or $health.Trim() -ne 'healthy') {
    throw "PostgreSQL is not healthy (status: $health)."
}

if ([string]::IsNullOrWhiteSpace($Dump)) {
    $latest = Get-ChildItem -LiteralPath (Join-Path $Root 'backups') -Filter '*.dump' |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($null -eq $latest) { throw 'No backup dump was found.' }
    $Dump = $latest.FullName
}
$Dump = (Resolve-Path -LiteralPath $Dump).Path

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$outDir = Join-Path $Root "backups\migration-check\$stamp"
New-Item -ItemType Directory -Force -Path $outDir | Out-Null

function Invoke-AdminPsql([string]$Database, [string]$Sql, [switch]$ReadOnly) {
    $options = if ($ReadOnly) { '-c default_transaction_read_only=on' } else { '' }
    $output = $Sql | docker exec -i -e "PGDATABASE=$Database" -e "PGOPTIONS=$options" zoom-accounting-postgres sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" psql -X -q -At -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$PGDATABASE"'
    if ($LASTEXITCODE -ne 0) { throw "PostgreSQL command failed on $Database." }
    $output
}

function Reset-Database([string]$Name) {
    Invoke-AdminPsql 'postgres' @"
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$Name' AND pid <> pg_backend_pid();
DROP DATABASE IF EXISTS $Name;
CREATE DATABASE $Name;
REVOKE ALL ON DATABASE $Name FROM PUBLIC;
GRANT CONNECT ON DATABASE $Name TO zoom_migrator;
GRANT CONNECT ON DATABASE $Name TO zoom_app;
"@ | Out-Null
}

# The same schema and extension preparation that Apply-Migrations.ps1 performs.
$bootstrapSql = @'
SET client_min_messages = warning;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
REVOKE CREATE ON SCHEMA public FROM zoom_app;
GRANT USAGE ON SCHEMA public TO zoom_app;
GRANT USAGE, CREATE ON SCHEMA public TO zoom_migrator;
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

. (Join-Path $PSScriptRoot 'Import-ToolPath.ps1')
Update-ZoomToolPath
. (Join-Path $PSScriptRoot 'Import-BackendEnv.ps1')

function Invoke-Runner([string]$Database) {
    Import-ZoomMigratorEnv -EnvFile $EnvFile
    $env:DATABASE_NAME = $Database
    $cargoExe = Join-Path $env:USERPROFILE '.cargo\bin\cargo.exe'
    & $cargoExe run --quiet --manifest-path (Join-Path $Root 'backend\Cargo.toml') --bin zoom-accounting-admin -- migrate
    $code = $LASTEXITCODE
    Remove-Item Env:DATABASE_MIGRATOR_PASSWORD, Env:DATABASE_PASSWORD, Env:SESSION_MAC_KEY -ErrorAction SilentlyContinue
    if ($code -ne 0) { throw "The migration runner failed for $Database." }
}

$fingerprintSql = @'
WITH s AS (SELECT oid, nspname FROM pg_namespace WHERE nspname IN ('public', 'app_private'))
SELECT line FROM (
    SELECT 'schema|' || n.nspname || '|' || pg_get_userbyid(n.nspowner) || '|' || coalesce(n.nspacl::text, '') AS line
    FROM pg_namespace n WHERE n.nspname IN ('public', 'app_private')
    UNION ALL
    SELECT 'extension|' || e.extname || '|' || n.nspname
    FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace
    UNION ALL
    SELECT 'relation|' || s.nspname || '.' || c.relname || '|' || c.relkind::text || '|' || pg_get_userbyid(c.relowner)
        || '|' || coalesce(c.relacl::text, '') || '|rls=' || c.relrowsecurity || '|force=' || c.relforcerowsecurity
    FROM pg_class c JOIN s ON s.oid = c.relnamespace
    WHERE c.relkind IN ('r', 'p', 'v', 'm', 'S', 'f')
    UNION ALL
    SELECT 'column|' || s.nspname || '.' || c.relname || '.' || a.attname || '|' || format_type(a.atttypid, a.atttypmod)
        || '|notnull=' || a.attnotnull || '|default=' || coalesce(pg_get_expr(d.adbin, d.adrelid), '')
        || '|' || coalesce(a.attacl::text, '')
    FROM pg_attribute a
    JOIN pg_class c ON c.oid = a.attrelid
    JOIN s ON s.oid = c.relnamespace
    LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
    WHERE a.attnum > 0 AND NOT a.attisdropped AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
    UNION ALL
    SELECT 'view|' || s.nspname || '.' || c.relname || '|' || md5(pg_get_viewdef(c.oid))
    FROM pg_class c JOIN s ON s.oid = c.relnamespace WHERE c.relkind IN ('v', 'm')
    UNION ALL
    SELECT 'constraint|' || s.nspname || '.' || c.relname || '.' || con.conname || '|' || pg_get_constraintdef(con.oid)
    FROM pg_constraint con JOIN pg_class c ON c.oid = con.conrelid JOIN s ON s.oid = c.relnamespace
    UNION ALL
    SELECT 'index|' || s.nspname || '.' || ic.relname || '|' || pg_get_indexdef(i.indexrelid)
    FROM pg_index i JOIN pg_class ic ON ic.oid = i.indexrelid JOIN s ON s.oid = ic.relnamespace
    UNION ALL
    SELECT 'trigger|' || s.nspname || '.' || c.relname || '.' || t.tgname || '|' || pg_get_triggerdef(t.oid)
        || '|enabled=' || t.tgenabled::text
    FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid JOIN s ON s.oid = c.relnamespace
    WHERE NOT t.tgisinternal
    UNION ALL
    SELECT 'policy|' || p.schemaname || '.' || p.tablename || '.' || p.policyname || '|' || p.cmd || '|'
        || array_to_string(p.roles, ',') || '|' || coalesce(p.qual, '') || '|' || coalesce(p.with_check, '')
    FROM pg_policies p WHERE p.schemaname IN ('public', 'app_private')
    UNION ALL
    SELECT 'function|' || s.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')'
        || '|definer=' || p.prosecdef || '|' || pg_get_userbyid(p.proowner) || '|' || coalesce(p.proacl::text, '')
        || '|' || coalesce(array_to_string(p.proconfig, ','), '') || '|' || md5(pg_get_functiondef(p.oid))
    FROM pg_proc p JOIN s ON s.oid = p.pronamespace
    WHERE p.prokind IN ('f', 'p')
      AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e')
    UNION ALL
    SELECT 'type|' || s.nspname || '.' || t.typname || '|' || t.typtype::text || '|'
        || coalesce((SELECT string_agg(e.enumlabel, ',' ORDER BY e.enumsortorder) FROM pg_enum e WHERE e.enumtypid = t.oid), '')
    FROM pg_type t JOIN s ON s.oid = t.typnamespace
    WHERE t.typtype IN ('e', 'd', 'c') AND NOT EXISTS (SELECT 1 FROM pg_class c WHERE c.oid = t.typrelid AND c.relkind <> 'c')
    UNION ALL
    SELECT 'default_acl|' || pg_get_userbyid(d.defaclrole) || '|' || coalesce(n.nspname, '') || '|' || d.defaclobjtype::text
        || '|' || d.defaclacl::text
    FROM pg_default_acl d LEFT JOIN pg_namespace n ON n.oid = d.defaclnamespace
    UNION ALL
    SELECT 'function_revision|' || count(*) || '|' || md5(coalesce(string_agg(signature || '=' || definition_hash, ';' ORDER BY signature), ''))
    FROM app_private.function_revision
    UNION ALL
    SELECT 'migrations|' || string_agg(version || ':' || success || ':' || encode(checksum, 'hex'), ';' ORDER BY version)
    FROM _sqlx_migrations
) AS catalog
ORDER BY line;
'@

function Save-Fingerprint([string]$Database, [string]$Label) {
    $path = Join-Path $outDir "$Label.catalog.txt"
    $lines = Invoke-AdminPsql $Database $fingerprintSql -ReadOnly
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllLines($path, [string[]]$lines, $utf8)
    $path
}

function Compare-Fingerprint([string]$Left, [string]$Right, [string]$Label) {
    $diff = git -C $Root diff --no-index --no-color --unified=0 -- $Left $Right
    $changed = @($diff | Where-Object { $_ -match '^[+-][a-z_]+\|' })
    $reportPath = Join-Path $outDir "$Label.diff.txt"
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllLines($reportPath, [string[]]@($diff), $utf8)
    Write-Output "$Label differing_catalog_lines=$($changed.Count) report=$reportPath"
    $changed | Select-Object -First 40 | ForEach-Object { Write-Output "  $_" }
}

Write-Output "dump=$Dump"
Write-Output "evidence=$outDir"

Reset-Database $fresh
Invoke-AdminPsql $fresh $bootstrapSql | Out-Null
Invoke-Runner $fresh
Write-Output "fresh_install=$fresh runner=ok"

Reset-Database $upgrade
$containerDump = '/tmp/zoom_accounting_migrate_check.dump'
docker cp $Dump "zoom-accounting-postgres:$containerDump" | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'The dump could not be copied into the container.' }
docker exec zoom-accounting-postgres sh -c "PGPASSWORD=`"`$POSTGRES_PASSWORD`" pg_restore -U `"`$POSTGRES_USER`" --dbname $upgrade --exit-on-error $containerDump"
$restoreCode = $LASTEXITCODE
docker exec zoom-accounting-postgres rm -f $containerDump | Out-Null
if ($restoreCode -ne 0) { throw 'pg_restore into the upgrade database failed. The business database was not changed.' }
$before = Invoke-AdminPsql $upgrade "SELECT count(*) FROM _sqlx_migrations;" -ReadOnly
Invoke-AdminPsql $upgrade $bootstrapSql | Out-Null
Invoke-Runner $upgrade
$after = Invoke-AdminPsql $upgrade "SELECT count(*) FROM _sqlx_migrations;" -ReadOnly
Write-Output "restored_upgrade=$upgrade migrations_before=$before migrations_after=$after runner=ok"

$businessPrint = Save-Fingerprint $business 'business'
$freshPrint = Save-Fingerprint $fresh 'fresh'
$upgradePrint = Save-Fingerprint $upgrade 'upgrade'
Compare-Fingerprint $businessPrint $freshPrint 'business_vs_fresh'
Compare-Fingerprint $businessPrint $upgradePrint 'business_vs_upgrade'
Compare-Fingerprint $freshPrint $upgradePrint 'fresh_vs_upgrade'
Write-Output 'The business database was only read.'
