$ErrorActionPreference = 'Stop'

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

$adminUser = $map['POSTGRES_ADMIN_USER']
$adminPassword = $map['POSTGRES_ADMIN_PASSWORD']
$database = $map['POSTGRES_DB']
if ([string]::IsNullOrWhiteSpace($adminUser) -or [string]::IsNullOrWhiteSpace($adminPassword) -or [string]::IsNullOrWhiteSpace($database)) {
    throw 'Database restore settings are incomplete.'
}
if ($database -ne 'zoom_accounting') {
    throw "Refusing to verify because POSTGRES_DB is '$database', not zoom_accounting."
}

$verify = 'zoom_accounting_restore_verify'
if ($verify -eq $database -or $verify -eq 'zoom_accounting_test') {
    throw 'The verification database name collides with a working database.'
}

$dump = $args[0]
if ([string]::IsNullOrWhiteSpace($dump)) {
    $latest = Get-ChildItem -LiteralPath (Join-Path $Root 'backups') -Filter '*.dump' |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if ($null -eq $latest) { throw 'No backup dump was found.' }
    $dump = $latest.FullName
}
if (-not (Test-Path -LiteralPath $dump)) { throw "Backup not found: $dump" }

$health = docker inspect --format "{{.State.Health.Status}}" zoom-accounting-postgres
if ($LASTEXITCODE -ne 0 -or $health.Trim() -ne 'healthy') {
    throw "PostgreSQL is not healthy (status: $health)."
}

$containerDump = '/tmp/zoom_accounting_restore_verify.dump'
docker cp $dump "zoom-accounting-postgres:$containerDump"
if ($LASTEXITCODE -ne 0) { throw 'The backup could not be copied into the container.' }

docker exec -e "PGPASSWORD=$adminPassword" zoom-accounting-postgres psql --username $adminUser --dbname postgres --no-password --set ON_ERROR_STOP=1 --command "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$verify' AND pid <> pg_backend_pid();"
if ($LASTEXITCODE -ne 0) { throw 'Could not disconnect the verification database. The business database was not changed.' }
docker exec -e "PGPASSWORD=$adminPassword" zoom-accounting-postgres psql --username $adminUser --dbname postgres --no-password --set ON_ERROR_STOP=1 --command "DROP DATABASE IF EXISTS $verify;"
if ($LASTEXITCODE -ne 0) { throw 'The old verification database could not be dropped. The business database was not changed.' }
docker exec -e "PGPASSWORD=$adminPassword" zoom-accounting-postgres psql --username $adminUser --dbname postgres --no-password --set ON_ERROR_STOP=1 --command "CREATE DATABASE $verify;"
if ($LASTEXITCODE -ne 0) { throw 'The verification database could not be created. The business database was not restored over.' }

docker exec -e "PGPASSWORD=$adminPassword" zoom-accounting-postgres pg_restore --username $adminUser --dbname $verify --no-owner --no-password --exit-on-error $containerDump
if ($LASTEXITCODE -ne 0) {
    throw 'pg_restore into the verification database failed. The business database was not changed.'
}

function Read-Counts([string]$dbname) {
    $sql = @"
SELECT 'companies' AS item, COUNT(*)::bigint AS n FROM companies
UNION ALL SELECT 'journals', COUNT(*) FROM journals
UNION ALL SELECT 'journal_lines', COUNT(*) FROM journal_lines
UNION ALL SELECT 'sales_invoices', COUNT(*) FROM sales_invoices
UNION ALL SELECT 'customer_receipts', COUNT(*) FROM customer_receipts
UNION ALL SELECT 'supplier_bills', COUNT(*) FROM supplier_bills
UNION ALL SELECT 'supplier_payments', COUNT(*) FROM supplier_payments
UNION ALL SELECT 'organizations', COUNT(*) FROM organizations
UNION ALL SELECT 'document_attachments', COUNT(*) FROM document_attachments
UNION ALL SELECT 'migrations', COUNT(*) FROM _sqlx_migrations
UNION ALL SELECT 'journal_imbalance', COUNT(*) FROM (
    SELECT j.id
    FROM journals j
    JOIN journal_lines l ON l.journal_id = j.id
    WHERE j.state = 'posted'
    GROUP BY j.id
    HAVING SUM(l.debit) <> SUM(l.credit)
) AS unbalanced
UNION ALL SELECT 'issued_invoices_without_journal', COUNT(*) FROM sales_invoices WHERE state = 'issued' AND journal_id IS NULL
UNION ALL SELECT 'posted_bills_without_journal', COUNT(*) FROM supplier_bills WHERE state = 'posted' AND journal_id IS NULL
UNION ALL SELECT 'attachments', COUNT(*) FROM document_attachments
UNION ALL SELECT 'posted_debit_fils', COALESCE(SUM(l.debit) * 1000, 0)::bigint
    FROM journal_lines l JOIN journals j ON j.id = l.journal_id WHERE j.state = 'posted'
UNION ALL SELECT 'posted_credit_fils', COALESCE(SUM(l.credit) * 1000, 0)::bigint
    FROM journal_lines l JOIN journals j ON j.id = l.journal_id WHERE j.state = 'posted';
"@
    docker exec -e "PGPASSWORD=$adminPassword" zoom-accounting-postgres psql --username $adminUser --dbname $dbname --no-password --tuples-only --no-align --field-separator '|' --command $sql
    if ($LASTEXITCODE -ne 0) { throw "Count query failed for $dbname" }
}

$sourceRows = @(Read-Counts $database)
$restoredRows = @(Read-Counts $verify)
$sourceMap = @{}
foreach ($row in $sourceRows) {
    if ([string]::IsNullOrWhiteSpace($row)) { continue }
    $parts = $row.Split('|')
    $sourceMap[$parts[0].Trim()] = $parts[1].Trim()
}
$mismatches = @()
Write-Output "dump=$dump"
Write-Output "verification_database=$verify"
foreach ($row in $restoredRows) {
    if ([string]::IsNullOrWhiteSpace($row)) { continue }
    $parts = $row.Split('|')
    $item = $parts[0].Trim()
    $restored = $parts[1].Trim()
    $source = $sourceMap[$item]
    Write-Output "$item source=$source restored=$restored"
    if ($source -ne $restored) { $mismatches += $item }
}
docker exec zoom-accounting-postgres rm -f $containerDump | Out-Null
if ($mismatches.Count -gt 0) {
    throw ("Restore verification mismatch: " + ($mismatches -join ', '))
}
$imbalance = ($restoredRows | Where-Object { $_ -like 'journal_imbalance|*' })
if ($imbalance -notlike 'journal_imbalance|0') {
    throw "Restored journals are not balanced: $imbalance"
}

$baseName = [System.IO.Path]::GetFileNameWithoutExtension($dump)
$manifestPath = Join-Path (Split-Path -Parent $dump) "$baseName.attachments.json"
$filesCopy = Join-Path (Split-Path -Parent $dump) "$baseName.files"
$isolated = Join-Path $Root 'backups\restore-verify-files'
$filesystemCount = docker exec -e "PGPASSWORD=$adminPassword" zoom-accounting-postgres psql --username $adminUser --dbname $verify --no-password --tuples-only --no-align --command "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'document_attachments' AND column_name = 'storage_mode';"
if ($LASTEXITCODE -ne 0) { throw 'Could not inspect restored attachment metadata.' }
if ($filesystemCount.Trim() -eq '0') {
    Write-Output 'attachment_files=legacy-bytea-inside-dump'
} else {
    $restoredFiles = docker exec -e "PGPASSWORD=$adminPassword" zoom-accounting-postgres psql --username $adminUser --dbname $verify --no-password --tuples-only --no-align --field-separator '|' --command "SELECT id::text, company_id::text, COALESCE(checksum_sha256, ''), byte_size::text, COALESCE(storage_key, '') FROM document_attachments WHERE storage_mode = 'filesystem' ORDER BY id::text;"
    if ($LASTEXITCODE -ne 0) { throw 'Could not read restored attachment rows.' }
    $restoredMode = docker exec -e "PGPASSWORD=$adminPassword" zoom-accounting-postgres psql --username $adminUser --dbname $verify --no-password --tuples-only --no-align --command "SELECT COUNT(*) FROM document_attachments WHERE storage_mode = 'database';"
    if ($LASTEXITCODE -ne 0) { throw 'Could not count restored database-mode attachments.' }
    Write-Output "database_mode_attachments=$($restoredMode.Trim())"
    $fileRows = @($restoredFiles | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if (-not (Test-Path -LiteralPath $manifestPath)) {
        if ($fileRows.Count -gt 0) {
            throw "Restored database has $($fileRows.Count) filesystem attachment(s) but $manifestPath is missing."
        }
        Write-Output 'attachment_files=none'
    } else {
        if (Test-Path -LiteralPath $isolated) {
            Remove-Item -LiteralPath $isolated -Recurse -Force
        }
        if (Test-Path -LiteralPath $filesCopy) {
            Copy-Item -LiteralPath $filesCopy -Destination $isolated -Recurse
        } else {
            New-Item -ItemType Directory -Force -Path $isolated | Out-Null
        }
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        $expected = @{}
        foreach ($entry in @($manifest.files)) {
            $key = [string]$entry.storage_key
            $target = Join-Path $isolated ("files\" + $key.Replace('/', '\'))
            if (-not (Test-Path -LiteralPath $target)) {
                throw "Restored attachment file missing: $($entry.id)"
            }
            $hash = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($hash -ne [string]$entry.checksum_sha256 -or (Get-Item -LiteralPath $target).Length -ne [int64]$entry.byte_size) {
                throw "Restored attachment checksum mismatch: $($entry.id)"
            }
            $expected[$key] = "$($entry.checksum_sha256)|$($entry.byte_size)"
        }
        foreach ($row in $fileRows) {
            $parts = $row.Split('|')
            $key = $parts[4].Trim()
            $recorded = "$($parts[2].Trim().ToLowerInvariant())|$($parts[3].Trim())"
            if (-not $expected.ContainsKey($key)) {
                throw "Restored database attachment has no backup file: $($parts[0].Trim())"
            }
            if ($expected[$key] -ne $recorded) {
                throw "Restored database attachment does not match the manifest: $($parts[0].Trim())"
            }
            $expected.Remove($key)
        }
        if ($expected.Count -gt 0) {
            throw ("Backup manifest has files that are not in the restored database: " + ($expected.Keys -join ', '))
        }
        Write-Output "attachment_restore_verified=$($fileRows.Count)"
        Write-Output "attachment_restore_directory=$isolated"
    }
}
Write-Output "restore_verified=yes"
