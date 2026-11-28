param(
    [string]$EnvFile,
    [string]$Container = 'zoom-accounting-postgres',
    [string]$DatabaseName,
    [string]$BackupDirectory,
    [string]$AttachmentRoot,
    [switch]$Disposable
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Database-Identity.ps1')

$Root = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($EnvFile)) {
    $EnvFile = Join-Path $Root '.env'
}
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
if ([string]::IsNullOrWhiteSpace($adminUser)) { $adminUser = $map['POSTGRES_USER'] }
$adminPassword = $map['POSTGRES_ADMIN_PASSWORD']
if ([string]::IsNullOrWhiteSpace($adminPassword)) { $adminPassword = $map['POSTGRES_PASSWORD'] }
$database = $DatabaseName
if ([string]::IsNullOrWhiteSpace($database)) { $database = $map['POSTGRES_DB'] }
if ([string]::IsNullOrWhiteSpace($database)) { $database = $map['DATABASE_NAME'] }
if ([string]::IsNullOrWhiteSpace($adminUser) -or [string]::IsNullOrWhiteSpace($adminPassword) -or [string]::IsNullOrWhiteSpace($database)) {
    throw 'Database backup settings are incomplete.'
}
if ($database -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
    throw 'The database name is not valid.'
}

$state = docker inspect --format "{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}" $Container
if ($LASTEXITCODE -ne 0) {
    throw "PostgreSQL container $Container is not available."
}
$state = $state.Trim()
if ($state -ne 'healthy' -and $state -ne 'running') {
    throw "PostgreSQL is not healthy (status: $state). Start it with docker compose up -d and wait."
}

$pgConnect = @()
if ($Disposable -or $Container -eq 'zoom-erp-remediation-pg') {
    $pgConnect = @('--host', '127.0.0.1', '--port', '5433')
}
if ($Disposable) {
    if ($Container -ne 'zoom-erp-remediation-pg') {
        throw 'A disposable backup must use the remediation database container.'
    }
    if ($database -eq 'zoom_accounting' -or $database -eq 'zoom_accounting_test') {
        throw "Refusing to back up $database on the disposable server."
    }
    $identity = Assert-ZoomRemediationServer -Container $Container -User $adminUser -Password $adminPassword
    Write-Output "inet_server_port=$($identity.Port)"
    Write-Output "cluster_name=$($identity.Cluster)"
}

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
if ([string]::IsNullOrWhiteSpace($BackupDirectory)) {
    $directory = Join-Path $Root 'backups'
} else {
    $directory = $BackupDirectory
}
New-Item -ItemType Directory -Force -Path $directory | Out-Null
$fileName = "$database-$stamp.dump"
$containerFile = "/tmp/$fileName"
$destination = Join-Path $directory $fileName

docker exec -e "PGPASSWORD=$adminPassword" $Container pg_dump @pgConnect --username $adminUser --dbname $database --format=custom --no-password --file=$containerFile
if ($LASTEXITCODE -ne 0) {
    throw 'pg_dump failed. The business database was not changed.'
}

$listing = docker exec -e "PGPASSWORD=$adminPassword" $Container pg_restore --list $containerFile
if ($LASTEXITCODE -ne 0) {
    docker exec $Container rm -f $containerFile | Out-Null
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
    docker exec $Container rm -f $containerFile | Out-Null
    throw ("The backup listing is missing: " + ($missing -join ', '))
}

docker cp "${Container}:$containerFile" $destination
if ($LASTEXITCODE -ne 0) {
    throw 'The backup could not be copied out of the container.'
}
docker exec $Container rm -f $containerFile | Out-Null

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
$column = docker exec -e "PGPASSWORD=$adminPassword" $Container psql @pgConnect --username $adminUser --dbname $database --no-password --tuples-only --no-align --command "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'document_attachments' AND column_name = 'storage_key';"
if ($LASTEXITCODE -ne 0) {
    throw 'The attachment column check failed. The database dump was kept.'
}
if ($column.Trim() -eq '0') {
    Write-Output 'attachment_files=legacy-bytea-inside-dump'
    return
}

$markTable = docker exec -e "PGPASSWORD=$adminPassword" $Container psql @pgConnect --username $adminUser --dbname $database --no-password --tuples-only --no-align --command "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'document_mark_versions';"
if ($LASTEXITCODE -ne 0) {
    throw 'The stamp file table check failed. The database dump was kept.'
}
$markSql = ''
if ($markTable.Trim() -eq '1') {
    $markSql = " UNION ALL SELECT id::text, company_id::text, checksum_sha256, byte_size::text, storage_key, 'mark' FROM document_mark_versions"
}
$stored = docker exec -e "PGPASSWORD=$adminPassword" $Container psql @pgConnect --username $adminUser --dbname $database --no-password --tuples-only --no-align --field-separator '|' --command "SELECT id::text, company_id::text, checksum_sha256, byte_size::text, storage_key, 'attachment' FROM document_attachments WHERE storage_mode = 'filesystem'$markSql ORDER BY 1;"
if ($LASTEXITCODE -ne 0) {
    throw 'The attachment metadata query failed. The database dump was kept.'
}
$databaseMode = docker exec -e "PGPASSWORD=$adminPassword" $Container psql @pgConnect --username $adminUser --dbname $database --no-password --tuples-only --no-align --command "SELECT COUNT(*) FROM document_attachments WHERE storage_mode = 'database';"
if ($LASTEXITCODE -ne 0) {
    throw 'The legacy attachment count failed. The database dump was kept.'
}
$importTable = docker exec -e "PGPASSWORD=$adminPassword" $Container psql @pgConnect --username $adminUser --dbname $database --no-password --tuples-only --no-align --command "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'import_files';"
if ($LASTEXITCODE -ne 0) {
    throw 'The import file table check failed. The database dump was kept.'
}
$storedImports = @()
if ($importTable.Trim() -eq '1') {
    $storedImports = docker exec -e "PGPASSWORD=$adminPassword" $Container psql @pgConnect --username $adminUser --dbname $database --no-password --tuples-only --no-align --field-separator '|' --command "SELECT id::text, company_id::text, sha256, byte_size::text FROM import_files ORDER BY 1;"
    if ($LASTEXITCODE -ne 0) {
        throw 'The import file query failed. The database dump was kept.'
    }
}

if (-not [string]::IsNullOrWhiteSpace($AttachmentRoot)) {
    $root = $AttachmentRoot
} else {
    $root = $map['ATTACHMENT_DIR']
    if ([string]::IsNullOrWhiteSpace($root)) {
        $local = [Environment]::GetFolderPath('LocalApplicationData')
        if ([string]::IsNullOrWhiteSpace($local)) {
            $root = Join-Path $HOME 'ZoomAccounting\attachments'
        } else {
            $root = Join-Path $local 'ZoomAccounting\attachments'
        }
    }
}
if ($Disposable) {
    Assert-NotLiveAttachmentRoot -Path $root
}
$rootFull = [System.IO.Path]::GetFullPath($root)
$filesRoot = [System.IO.Path]::GetFullPath((Join-Path $rootFull 'files'))
$importsRoot = [System.IO.Path]::GetFullPath((Join-Path $rootFull 'imports'))
$keyPattern = '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
$entries = @()
$importEntries = @()
if (Test-Path -LiteralPath $filesCopy) {
    Remove-Item -LiteralPath $filesCopy -Recurse -Force
}

function Copy-ReferencedFile {
    param(
        [string]$Id,
        [string]$SourceFull,
        [string]$TreeRoot,
        [string]$Checksum,
        [int64]$Size,
        [string]$Target
    )
    if (-not $SourceFull.StartsWith($TreeRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "File $Id is outside its storage root. The database dump was kept and no file was copied."
    }
    if (-not (Test-Path -LiteralPath $SourceFull)) {
        throw "Missing file for $Id. The database dump was kept."
    }
    $item = Get-Item -LiteralPath $SourceFull -Force
    if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw "Refusing to follow a link for $Id."
    }
    $hash = (Get-FileHash -LiteralPath $SourceFull -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($hash -ne $Checksum -or $item.Length -ne $Size) {
        throw "File $Id does not match its checksum or size. The database dump was kept."
    }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Target) | Out-Null
    Copy-Item -LiteralPath $SourceFull -Destination $Target
    $hash
}

foreach ($row in @($stored)) {
    if ([string]::IsNullOrWhiteSpace($row)) { continue }
    $parts = $row.Split('|')
    if ($parts.Count -lt 6) { throw "Attachment row could not be read: $row" }
    $id = $parts[0].Trim()
    $companyId = $parts[1].Trim()
    $checksum = $parts[2].Trim().ToLowerInvariant()
    $size = [int64]$parts[3].Trim()
    $key = $parts[4].Trim()
    $kind = $parts[5].Trim()
    if ($kind -ne 'attachment' -and $kind -ne 'mark') {
        throw "Refusing file kind for $id. The database dump was kept and no file was copied."
    }
    if ($key -notmatch $keyPattern -or $key -ne "$companyId/$id") {
        throw "Refusing attachment key $id. The database dump was kept and no file was copied."
    }
    $source = Join-Path $filesRoot ($key.Replace('/', '\'))
    $sourceFull = [System.IO.Path]::GetFullPath($source)
    $target = Join-Path $filesCopy ("files\" + $key.Replace('/', '\'))
    Copy-ReferencedFile -Id $id -SourceFull $sourceFull -TreeRoot $filesRoot -Checksum $checksum -Size $size -Target $target | Out-Null
    $entries += [ordered]@{
        id = $id
        company_id = $companyId
        checksum_sha256 = $checksum
        byte_size = $size
        storage_key = $key
        kind = $kind
    }
}

foreach ($row in @($storedImports)) {
    if ([string]::IsNullOrWhiteSpace($row)) { continue }
    $parts = $row.Split('|')
    if ($parts.Count -lt 4) { throw "Import file row could not be read: $row" }
    $id = $parts[0].Trim()
    $companyId = $parts[1].Trim()
    $checksum = $parts[2].Trim().ToLowerInvariant()
    $size = [int64]$parts[3].Trim()
    $key = "$companyId/$id"
    if ($key -notmatch $keyPattern) {
        throw "Refusing import key $id. The database dump was kept and no file was copied."
    }
    $source = Join-Path $importsRoot ($key.Replace('/', '\'))
    $sourceFull = [System.IO.Path]::GetFullPath($source)
    $target = Join-Path $filesCopy ("imports\" + $key.Replace('/', '\'))
    Copy-ReferencedFile -Id $id -SourceFull $sourceFull -TreeRoot $importsRoot -Checksum $checksum -Size $size -Target $target | Out-Null
    $importEntries += [ordered]@{
        id = $id
        company_id = $companyId
        checksum_sha256 = $checksum
        byte_size = $size
        storage_key = "imports/$key"
        kind = 'import'
    }
}

$manifest = [ordered]@{
    database_mode_attachments = [int]$databaseMode.Trim()
    files = @($entries)
    imports = @($importEntries)
}
$manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $manifestPath -Encoding utf8
Write-Output "attachment_manifest=$manifestPath"
Write-Output "attachment_files=$($entries.Count)"
Write-Output "import_files=$($importEntries.Count)"
Write-Output "database_mode_attachments=$($databaseMode.Trim())"
