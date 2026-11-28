param(
    [Parameter(Position = 0)][string]$Dump,
    [string]$EnvFile,
    [string]$Container = 'zoom-accounting-postgres',
    [string]$SourceDatabase,
    [string]$VerifyDatabase = 'zoom_accounting_restore_verify',
    [string]$AttachmentDestination,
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
    if ($trimmed.Length -eq 0 -or $trimmed.StartsWith('#')) { continue }
    $separator = $trimmed.IndexOf('=')
    if ($separator -lt 1) { continue }
    $map[$trimmed.Substring(0, $separator).Trim()] = $trimmed.Substring($separator + 1).Trim()
}

$adminUser = $map['POSTGRES_ADMIN_USER']
if ([string]::IsNullOrWhiteSpace($adminUser)) { $adminUser = $map['POSTGRES_USER'] }
$adminPassword = $map['POSTGRES_ADMIN_PASSWORD']
if ([string]::IsNullOrWhiteSpace($adminPassword)) { $adminPassword = $map['POSTGRES_PASSWORD'] }
$database = $SourceDatabase
if ([string]::IsNullOrWhiteSpace($database)) { $database = $map['POSTGRES_DB'] }
if ([string]::IsNullOrWhiteSpace($database)) { $database = $map['DATABASE_NAME'] }
if ([string]::IsNullOrWhiteSpace($adminUser) -or [string]::IsNullOrWhiteSpace($adminPassword) -or [string]::IsNullOrWhiteSpace($database)) {
    throw 'Database restore settings are incomplete.'
}
if (-not $Disposable -and $database -ne 'zoom_accounting') {
    throw "Refusing to verify because the source database is '$database', not zoom_accounting."
}
if ($Disposable -and ($database -eq 'zoom_accounting' -or $database -eq 'zoom_accounting_test')) {
    throw "Refusing to verify $database on the disposable server."
}
if ($VerifyDatabase -eq $database) {
    throw 'The verification database name collides with the source database.'
}

if ([string]::IsNullOrWhiteSpace($Dump)) {
    $latest = Get-ChildItem -LiteralPath (Join-Path $Root 'backups') -Filter '*.dump' |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if ($null -eq $latest) { throw 'No backup dump was found.' }
    $Dump = $latest.FullName
}
if ([string]::IsNullOrWhiteSpace($AttachmentDestination)) {
    $AttachmentDestination = Join-Path $Root 'backups\restore-verify-files'
}
if ([string]::IsNullOrWhiteSpace($AttachmentRoot)) {
    $AttachmentRoot = $map['ATTACHMENT_DIR']
}

& (Join-Path $PSScriptRoot 'Restore-Database.ps1') `
    -Dump $Dump `
    -TargetDatabase $VerifyDatabase `
    -AttachmentDestination $AttachmentDestination `
    -EnvFile $EnvFile `
    -Container $Container `
    -ReplaceDestination `
    -Disposable:$Disposable
if ($LASTEXITCODE -ne 0) {
    throw 'Restore into the new database failed.'
}

$pgConnect = @()
if ($Disposable -or $Container -eq 'zoom-erp-remediation-pg') {
    $pgConnect = @('--host', '127.0.0.1', '--port', '5433')
}

function Read-Counts([string]$dbname) {
    $extra = @()
    $membership = docker exec -e "PGPASSWORD=$adminPassword" $Container psql @pgConnect --username $adminUser --dbname $dbname --no-password --tuples-only --no-align --command "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'company_memberships';"
    if ($LASTEXITCODE -ne 0) { throw "Count query failed for $dbname" }
    if ($membership.Trim() -eq '1') {
        $extra += "UNION ALL SELECT 'company_memberships', COUNT(*) FROM company_memberships"
    }
    $personal = docker exec -e "PGPASSWORD=$adminPassword" $Container psql @pgConnect --username $adminUser --dbname $dbname --no-password --tuples-only --no-align --command "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'asset_documents' AND column_name = 'personal';"
    if ($LASTEXITCODE -ne 0) { throw "Count query failed for $dbname" }
    if ($personal.Trim() -eq '1') {
        $extra += "UNION ALL SELECT 'personal_documents', COUNT(*) FROM asset_documents WHERE personal"
    }
    $salary = docker exec -e "PGPASSWORD=$adminPassword" $Container psql @pgConnect --username $adminUser --dbname $dbname --no-password --tuples-only --no-align --command "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'asset_documents' AND column_name = 'salary_related';"
    if ($LASTEXITCODE -ne 0) { throw "Count query failed for $dbname" }
    if ($salary.Trim() -eq '1') {
        $extra += "UNION ALL SELECT 'salary_documents', COUNT(*) FROM asset_documents WHERE salary_related"
    }
    $imports = docker exec -e "PGPASSWORD=$adminPassword" $Container psql @pgConnect --username $adminUser --dbname $dbname --no-password --tuples-only --no-align --command "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'import_files';"
    if ($LASTEXITCODE -ne 0) { throw "Count query failed for $dbname" }
    if ($imports.Trim() -eq '1') {
        $extra += "UNION ALL SELECT 'import_files', COUNT(*) FROM import_files"
    }
    $extraSql = ''
    if ($extra.Count -gt 0) {
        $extraSql = "`n" + ($extra -join "`n")
    }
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
    FROM journal_lines l JOIN journals j ON j.id = l.journal_id WHERE j.state = 'posted'$extraSql;
"@
    docker exec -e "PGPASSWORD=$adminPassword" $Container psql @pgConnect --username $adminUser --dbname $dbname --no-password --tuples-only --no-align --field-separator '|' --command $sql
    if ($LASTEXITCODE -ne 0) { throw "Count query failed for $dbname" }
}

if ($Disposable) {
    $identity = Assert-ZoomRemediationServer -Container $Container -User $adminUser -Password $adminPassword
    Write-Output "inet_server_port=$($identity.Port)"
    Write-Output "cluster_name=$($identity.Cluster)"
}

$sourceRows = @(Read-Counts $database)
$restoredRows = @(Read-Counts $VerifyDatabase)
$sourceMap = @{}
foreach ($row in $sourceRows) {
    if ([string]::IsNullOrWhiteSpace($row)) { continue }
    $parts = $row.Split('|')
    $sourceMap[$parts[0].Trim()] = $parts[1].Trim()
}
$mismatches = @()
Write-Output "dump=$Dump"
Write-Output "verification_database=$VerifyDatabase"
foreach ($row in $restoredRows) {
    if ([string]::IsNullOrWhiteSpace($row)) { continue }
    $parts = $row.Split('|')
    $item = $parts[0].Trim()
    $restored = $parts[1].Trim()
    $source = $sourceMap[$item]
    Write-Output "$item source=$source restored=$restored"
    if ($source -ne $restored) { $mismatches += $item }
}
if ($mismatches.Count -gt 0) {
    throw ("Restore verification mismatch: " + ($mismatches -join ', '))
}
$imbalance = @($restoredRows | Where-Object { $_ -like 'journal_imbalance|*' } | Select-Object -First 1)
if ($imbalance.Count -lt 1 -or $imbalance[0].Trim() -ne 'journal_imbalance|0') {
    throw "Restored journals are not balanced: $imbalance"
}

$baseName = [System.IO.Path]::GetFileNameWithoutExtension($Dump)
$manifestPath = Join-Path (Split-Path -Parent $Dump) "$baseName.attachments.json"
$hashCount = 0
if (-not [string]::IsNullOrWhiteSpace($AttachmentRoot) -and (Test-Path -LiteralPath $manifestPath)) {
    Assert-NotLiveAttachmentRoot -Path $AttachmentRoot
    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    $sourceRoot = [System.IO.Path]::GetFullPath($AttachmentRoot)
    $restoredRoot = [System.IO.Path]::GetFullPath($AttachmentDestination)
    $pairs = @()
    foreach ($entry in @($manifest.files)) {
        if ($null -eq $entry) { continue }
        $pairs += [pscustomobject]@{
            Id = [string]$entry.id
            Relative = 'files\' + ([string]$entry.storage_key).Replace('/', '\')
            Checksum = ([string]$entry.checksum_sha256).ToLowerInvariant()
            Size = [int64]$entry.byte_size
        }
    }
    if ($manifest.PSObject.Properties.Name -contains 'imports' -and $null -ne $manifest.imports) {
        foreach ($entry in @($manifest.imports)) {
            if ($null -eq $entry) { continue }
            $key = [string]$entry.storage_key
            if ($key.StartsWith('imports/')) { $key = $key.Substring(8) }
            $pairs += [pscustomobject]@{
                Id = [string]$entry.id
                Relative = 'imports\' + $key.Replace('/', '\')
                Checksum = ([string]$entry.checksum_sha256).ToLowerInvariant()
                Size = [int64]$entry.byte_size
            }
        }
    }
    foreach ($pair in $pairs) {
        $sourceFile = Join-Path $sourceRoot $pair.Relative
        $restoredFile = Join-Path $restoredRoot $pair.Relative
        if (-not (Test-Path -LiteralPath $sourceFile) -or -not (Test-Path -LiteralPath $restoredFile)) {
            throw "Source and restored bytes are not both present for $($pair.Id)."
        }
        $sourceHash = (Get-FileHash -LiteralPath $sourceFile -Algorithm SHA256).Hash.ToLowerInvariant()
        $restoredHash = (Get-FileHash -LiteralPath $restoredFile -Algorithm SHA256).Hash.ToLowerInvariant()
        $sourceSize = (Get-Item -LiteralPath $sourceFile).Length
        $restoredSize = (Get-Item -LiteralPath $restoredFile).Length
        if ($sourceHash -ne $restoredHash -or $sourceHash -ne $pair.Checksum -or $sourceSize -ne $pair.Size -or $restoredSize -ne $pair.Size) {
            throw "Restored file does not match the source file: $($pair.Id)"
        }
        $hashCount += 1
    }
    Write-Output "source_hash_compare=match"
    Write-Output "source_hash_compare_count=$hashCount"
}
Write-Output "restore_verified=yes"
