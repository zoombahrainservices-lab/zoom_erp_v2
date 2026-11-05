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

$baseName = [System.IO.Path]::GetFileNameWithoutExtension($destination)
$manifestPath = Join-Path $directory "$baseName.attachments.json"
$filesCopy = Join-Path $directory "$baseName.files"
$column = docker exec -e "PGPASSWORD=$adminPassword" zoom-accounting-postgres psql --username $adminUser --dbname $database --no-password --tuples-only --no-align --command "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'document_attachments' AND column_name = 'storage_key';"
if ($LASTEXITCODE -ne 0) {
    throw 'The attachment column check failed. The database dump was kept.'
}
if ($column.Trim() -eq '0') {
    Write-Output 'attachment_files=legacy-bytea-inside-dump'
    return
}

$stored = docker exec -e "PGPASSWORD=$adminPassword" zoom-accounting-postgres psql --username $adminUser --dbname $database --no-password --tuples-only --no-align --field-separator '|' --command "SELECT id::text, company_id::text, checksum_sha256, byte_size::text, storage_key FROM document_attachments WHERE storage_mode = 'filesystem' ORDER BY id::text;"
if ($LASTEXITCODE -ne 0) {
    throw 'The attachment metadata query failed. The database dump was kept.'
}
$databaseMode = docker exec -e "PGPASSWORD=$adminPassword" zoom-accounting-postgres psql --username $adminUser --dbname $database --no-password --tuples-only --no-align --command "SELECT COUNT(*) FROM document_attachments WHERE storage_mode = 'database';"
if ($LASTEXITCODE -ne 0) {
    throw 'The legacy attachment count failed. The database dump was kept.'
}

$root = $map['ATTACHMENT_DIR']
if ([string]::IsNullOrWhiteSpace($root)) {
    $local = [Environment]::GetFolderPath('LocalApplicationData')
    if ([string]::IsNullOrWhiteSpace($local)) {
        $root = Join-Path $HOME 'ZoomAccounting\attachments'
    } else {
        $root = Join-Path $local 'ZoomAccounting\attachments'
    }
}
$rootFull = [System.IO.Path]::GetFullPath($root)
$filesRoot = [System.IO.Path]::GetFullPath((Join-Path $rootFull 'files'))
$keyPattern = '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
$entries = @()
if (Test-Path -LiteralPath $filesCopy) {
    Remove-Item -LiteralPath $filesCopy -Recurse -Force
}
foreach ($row in @($stored)) {
    if ([string]::IsNullOrWhiteSpace($row)) { continue }
    $parts = $row.Split('|')
    if ($parts.Count -lt 5) { throw "Attachment row could not be read: $row" }
    $id = $parts[0].Trim()
    $companyId = $parts[1].Trim()
    $checksum = $parts[2].Trim().ToLowerInvariant()
    $size = [int64]$parts[3].Trim()
    $key = $parts[4].Trim()
    if ($key -notmatch $keyPattern -or $key -ne "$companyId/$id") {
        throw "Refusing attachment key $id. The database dump was kept and no file was copied."
    }
    $source = Join-Path $filesRoot ($key.Replace('/', '\'))
    $sourceFull = [System.IO.Path]::GetFullPath($source)
    if (-not $sourceFull.StartsWith($filesRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Attachment $id is outside the storage root."
    }
    if (-not (Test-Path -LiteralPath $sourceFull)) {
        throw "Missing attachment file for $id. The database dump was kept."
    }
    $item = Get-Item -LiteralPath $sourceFull -Force
    if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw "Refusing to follow a link for attachment $id."
    }
    $hash = (Get-FileHash -LiteralPath $sourceFull -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($hash -ne $checksum -or $item.Length -ne $size) {
        throw "Attachment $id does not match its checksum. The database dump was kept."
    }
    $target = Join-Path $filesCopy ("files\" + $key.Replace('/', '\'))
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
    Copy-Item -LiteralPath $sourceFull -Destination $target
    $entries += [ordered]@{
        id = $id
        company_id = $companyId
        checksum_sha256 = $checksum
        byte_size = $size
        storage_key = $key
    }
}
$manifest = [ordered]@{
    database_mode_attachments = [int]$databaseMode.Trim()
    files = @($entries)
}
$manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $manifestPath -Encoding utf8
Write-Output "attachment_manifest=$manifestPath"
Write-Output "attachment_files=$($entries.Count)"
Write-Output "database_mode_attachments=$($databaseMode.Trim())"
