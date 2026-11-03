$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $PSScriptRoot
$EnvFile = Join-Path $Root '.env'
if (-not (Test-Path -LiteralPath $EnvFile)) {
    throw "Missing $EnvFile. Run .\scripts\Initialize-LocalConfig.ps1 first."
}

$map = @{}
foreach ($line in Get-Content -LiteralPath $EnvFile) {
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

$adminUser = $map['POSTGRES_ADMIN_USER']
$adminPassword = $map['POSTGRES_ADMIN_PASSWORD']
$database = $map['POSTGRES_DB']
if ([string]::IsNullOrWhiteSpace($adminUser) -or [string]::IsNullOrWhiteSpace($adminPassword) -or [string]::IsNullOrWhiteSpace($database)) {
    throw 'Database backup settings are incomplete.'
}

$health = docker inspect --format "{{.State.Health.Status}}" zoom-accounting-postgres
if ($LASTEXITCODE -ne 0 -or $health.Trim() -ne 'healthy') {
    throw "PostgreSQL is not healthy (status: $health). Start it with docker compose up -d and wait."
}

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$directory = Join-Path $Root 'backups'
New-Item -ItemType Directory -Force -Path $directory | Out-Null
$fileName = "$database-$stamp.dump"
$containerFile = "/tmp/$fileName"
$destination = Join-Path $directory $fileName

docker exec -e "PGPASSWORD=$adminPassword" zoom-accounting-postgres pg_dump --username $adminUser --dbname $database --format=custom --no-password --file=$containerFile
if ($LASTEXITCODE -ne 0) {
    throw 'pg_dump failed. The business database was not changed.'
}

$listing = docker exec -e "PGPASSWORD=$adminPassword" zoom-accounting-postgres pg_restore --list $containerFile
if ($LASTEXITCODE -ne 0) {
    docker exec zoom-accounting-postgres rm -f $containerFile | Out-Null
    throw 'The backup could not be read with pg_restore --list.'
}

$required = @('companies', 'journals', 'journal_lines', 'accounting_accounts', 'organizations')
$missing = @()
foreach ($table in $required) {
    $pattern = "TABLE DATA public $table "
    $found = @($listing | Where-Object { $_ -match [regex]::Escape($pattern) })
    if ($found.Count -eq 0) {
        $missing += $table
    }
}
if ($missing.Count -gt 0) {
    docker exec zoom-accounting-postgres rm -f $containerFile | Out-Null
    throw ("The backup listing is missing: " + ($missing -join ', '))
}

docker cp "zoom-accounting-postgres:$containerFile" $destination
if ($LASTEXITCODE -ne 0) {
    throw 'The backup could not be copied out of the container.'
}
docker exec zoom-accounting-postgres rm -f $containerFile | Out-Null

$bytes = (Get-Item -LiteralPath $destination).Length
if ($bytes -lt 1024) {
    throw 'The backup file is too small to contain the database.'
}
$tableCount = ([regex]::Matches(($listing -join "`n"), 'TABLE DATA public ')).Count
Write-Output "backup=$destination"
Write-Output "bytes=$bytes"
Write-Output "tables=$tableCount"
Write-Output "readable=pg_restore --list"
