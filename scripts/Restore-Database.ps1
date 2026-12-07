param(
    [Parameter(Mandatory = $true)][string]$Dump,
    [Parameter(Mandatory = $true)][string]$TargetDatabase,
    [Parameter(Mandatory = $true)][string]$AttachmentDestination,
    [string]$EnvFile,
    [string]$Container = 'zoom-accounting-postgres',
    [switch]$Disposable,
    [switch]$ReplaceDestination
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Database-Identity.ps1')

$protected = @(
    'zoom_accounting',
    'zoom_accounting_test',
    'zoom_erp_remediation',
    'postgres',
    'template0',
    'template1'
)
$droppable = @('zoom_restore_drill', 'zoom_accounting_restore_verify', 'zoom_recon_20261206', 'zoom_recon_20261206_imp', 'zoom_recon_20261206_fix', 'zoom_post_20261206', 'zoom_vatfix_20261207', 'zoom_qafix_20261207')
if ($TargetDatabase -notmatch '^[a-z_][a-z0-9_]*$') {
    throw 'The restore database name is not valid.'
}
if ($protected -contains $TargetDatabase) {
    throw "Refusing to restore over $TargetDatabase."
}
if ($droppable -notcontains $TargetDatabase) {
    throw "Refusing to create or replace database $TargetDatabase."
}

$Root = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($EnvFile)) {
    $EnvFile = Join-Path $Root '.env'
}
if (-not (Test-Path -LiteralPath $EnvFile)) {
    throw "Missing $EnvFile."
}
if (-not (Test-Path -LiteralPath $Dump)) {
    throw "Backup not found: $Dump"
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
if ([string]::IsNullOrWhiteSpace($adminUser) -or [string]::IsNullOrWhiteSpace($adminPassword)) {
    throw 'Database restore settings are incomplete.'
}

$destination = [System.IO.Path]::GetFullPath($AttachmentDestination).TrimEnd('\')
Assert-NotLiveAttachmentRoot -Path $destination
$sourceAttachment = $map['ATTACHMENT_DIR']
if (-not [string]::IsNullOrWhiteSpace($sourceAttachment)) {
    $sourceFull = [System.IO.Path]::GetFullPath($sourceAttachment).TrimEnd('\')
    if ($destination.Equals($sourceFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw 'Refusing to restore over the attachment directory named in the environment file.'
    }
}
$scratch = [System.IO.Path]::GetFullPath((Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'zoom-erp-remediation\attachments-restore')).TrimEnd('\')
$verifyFolder = [System.IO.Path]::GetFullPath((Join-Path $Root 'backups\restore-verify-files')).TrimEnd('\')
$allowedReplace = $destination.StartsWith($scratch + '\', [System.StringComparison]::OrdinalIgnoreCase) -or
    $destination.Equals($verifyFolder, [System.StringComparison]::OrdinalIgnoreCase)
if (Test-Path -LiteralPath $destination) {
    $existing = @(Get-ChildItem -LiteralPath $destination -Force)
    if ($existing.Count -gt 0) {
        if (-not $ReplaceDestination -or -not $allowedReplace) {
            throw 'The restore directory is not an empty scratch folder.'
        }
        Remove-Item -LiteralPath $destination -Recurse -Force
    }
}
New-Item -ItemType Directory -Force -Path $destination | Out-Null

function Assert-BeforeWrite {
    if ($Disposable -or $Container -eq 'zoom-erp-remediation-pg') {
        if ($Container -ne 'zoom-erp-remediation-pg') {
            throw 'A disposable restore must use the remediation database container.'
        }
        $checked = Assert-ZoomRemediationServer -Container $Container -User $adminUser -Password $adminPassword
        Write-Output "inet_server_port=$($checked.Port)"
        Write-Output "cluster_name=$($checked.Cluster)"
    }
}

$pgConnect = @()
if ($Disposable -or $Container -eq 'zoom-erp-remediation-pg') {
    $pgConnect = @('--host', '127.0.0.1', '--port', '5433')
}
Assert-BeforeWrite

$state = docker inspect --format "{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}" $Container
if ($LASTEXITCODE -ne 0 -or ($state.Trim() -ne 'healthy' -and $state.Trim() -ne 'running')) {
    throw "PostgreSQL is not healthy (status: $state)."
}

$containerDump = "/tmp/$TargetDatabase.dump"
docker cp $Dump "${Container}:$containerDump"
if ($LASTEXITCODE -ne 0) { throw 'The backup could not be copied into the container.' }

Assert-BeforeWrite
docker exec -e "PGPASSWORD=$adminPassword" $Container psql @pgConnect --username $adminUser --dbname postgres --no-password --set ON_ERROR_STOP=1 --command "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$TargetDatabase' AND pid <> pg_backend_pid();"
if ($LASTEXITCODE -ne 0) { throw 'Could not disconnect the restore database.' }
Assert-BeforeWrite
docker exec -e "PGPASSWORD=$adminPassword" $Container psql @pgConnect --username $adminUser --dbname postgres --no-password --set ON_ERROR_STOP=1 --command "DROP DATABASE IF EXISTS $TargetDatabase;"
if ($LASTEXITCODE -ne 0) { throw 'The restore database could not be dropped.' }
Assert-BeforeWrite
docker exec -e "PGPASSWORD=$adminPassword" $Container psql @pgConnect --username $adminUser --dbname postgres --no-password --set ON_ERROR_STOP=1 --command "CREATE DATABASE $TargetDatabase;"
if ($LASTEXITCODE -ne 0) { throw 'The restore database could not be created.' }

docker exec -e "PGPASSWORD=$adminPassword" $Container pg_restore @pgConnect --username $adminUser --dbname $TargetDatabase --no-owner --no-password --exit-on-error $containerDump
if ($LASTEXITCODE -ne 0) {
    throw 'pg_restore into the new database failed. The source database was not changed.'
}
docker exec -e "PGPASSWORD=$adminPassword" $Container psql @pgConnect --username $adminUser --dbname postgres --no-password --set ON_ERROR_STOP=1 --command "GRANT CONNECT ON DATABASE $TargetDatabase TO zoom_app; GRANT CONNECT ON DATABASE $TargetDatabase TO zoom_migrator;"
if ($LASTEXITCODE -ne 0) { throw 'The restore database could not be opened by the application role.' }
docker exec $Container rm -f $containerDump | Out-Null

$baseName = [System.IO.Path]::GetFileNameWithoutExtension($Dump)
$manifestPath = Join-Path (Split-Path -Parent $Dump) "$baseName.attachments.json"
$filesCopy = Join-Path (Split-Path -Parent $Dump) "$baseName.files"
$filesystemCount = docker exec -e "PGPASSWORD=$adminPassword" $Container psql @pgConnect --username $adminUser --dbname $TargetDatabase --no-password --tuples-only --no-align --command "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'document_attachments' AND column_name = 'storage_mode';"
if ($LASTEXITCODE -ne 0) { throw 'Could not inspect restored attachment metadata.' }

function Copy-ManifestEntry {
    param($Entry, [string]$Relative)
    $source = Join-Path $filesCopy ($Relative.Replace('/', '\'))
    $target = Join-Path $destination ($Relative.Replace('/', '\'))
    if (-not (Test-Path -LiteralPath $source)) {
        throw "Backup is missing file $($Entry.id)."
    }
    $sourceItem = Get-Item -LiteralPath $source -Force
    if ($sourceItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw "Refusing to follow a link for $($Entry.id)."
    }
    $hash = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($hash -ne ([string]$Entry.checksum_sha256).ToLowerInvariant() -or $sourceItem.Length -ne [int64]$Entry.byte_size) {
        throw "Backup file checksum mismatch: $($Entry.id)"
    }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
    Copy-Item -LiteralPath $source -Destination $target
    $copied = Get-Item -LiteralPath $target -Force
    $copiedHash = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($copiedHash -ne $hash -or $copied.Length -ne $sourceItem.Length) {
        throw "Restored file checksum mismatch: $($Entry.id)"
    }
}

$fileCount = 0
$importCount = 0
if ($filesystemCount.Trim() -ne '0') {
    if (-not (Test-Path -LiteralPath $manifestPath)) {
        $referenced = docker exec -e "PGPASSWORD=$adminPassword" $Container psql @pgConnect --username $adminUser --dbname $TargetDatabase --no-password --tuples-only --no-align --command "SELECT COUNT(*) FROM document_attachments WHERE storage_mode = 'filesystem';"
        if ($LASTEXITCODE -ne 0) { throw 'Could not count restored filesystem attachments.' }
        if ([int]$referenced.Trim() -gt 0) {
            throw "Restored database has filesystem attachments but $manifestPath is missing."
        }
    } else {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        foreach ($entry in @($manifest.files)) {
            if ($null -eq $entry) { continue }
            $key = [string]$entry.storage_key
            Copy-ManifestEntry -Entry $entry -Relative ("files/" + $key)
            $fileCount += 1
        }
        $imports = @()
        if ($manifest.PSObject.Properties.Name -contains 'imports' -and $null -ne $manifest.imports) {
            $imports = @($manifest.imports)
        }
        foreach ($entry in $imports) {
            if ($null -eq $entry) { continue }
            $key = [string]$entry.storage_key
            if ($key.StartsWith('imports/')) {
                $relative = $key
            } else {
                $relative = "imports/$key"
            }
            Copy-ManifestEntry -Entry $entry -Relative $relative
            $importCount += 1
        }

        $markTable = docker exec -e "PGPASSWORD=$adminPassword" $Container psql @pgConnect --username $adminUser --dbname $TargetDatabase --no-password --tuples-only --no-align --command "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'document_mark_versions';"
        if ($LASTEXITCODE -ne 0) { throw 'Could not inspect restored stamp files.' }
        $markSql = ''
        if ($markTable.Trim() -eq '1') {
            $markSql = " UNION ALL SELECT id::text, company_id::text, checksum_sha256, byte_size::text, storage_key FROM document_mark_versions"
        }
        $restoredFiles = docker exec -e "PGPASSWORD=$adminPassword" $Container psql @pgConnect --username $adminUser --dbname $TargetDatabase --no-password --tuples-only --no-align --field-separator '|' --command "SELECT id::text, company_id::text, COALESCE(checksum_sha256, ''), byte_size::text, COALESCE(storage_key, '') FROM document_attachments WHERE storage_mode = 'filesystem'$markSql ORDER BY 1;"
        if ($LASTEXITCODE -ne 0) { throw 'Could not read restored attachment rows.' }
        $expected = @{}
        foreach ($entry in @($manifest.files)) {
            if ($null -eq $entry) { continue }
            $expected[[string]$entry.storage_key] = "$([string]$entry.checksum_sha256)|$([string]$entry.byte_size)"
        }
        foreach ($row in @($restoredFiles)) {
            if ([string]::IsNullOrWhiteSpace($row)) { continue }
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
            throw ("Backup manifest has files that are not in the restored database: " + (($expected.Keys | Select-Object -First 8) -join ', '))
        }

        $importTable = docker exec -e "PGPASSWORD=$adminPassword" $Container psql @pgConnect --username $adminUser --dbname $TargetDatabase --no-password --tuples-only --no-align --command "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'import_files';"
        if ($LASTEXITCODE -ne 0) { throw 'Could not inspect restored import files.' }
        if ($importTable.Trim() -eq '1') {
            $importRows = docker exec -e "PGPASSWORD=$adminPassword" $Container psql @pgConnect --username $adminUser --dbname $TargetDatabase --no-password --tuples-only --no-align --field-separator '|' --command "SELECT id::text, company_id::text, sha256, byte_size::text FROM import_files ORDER BY 1;"
            if ($LASTEXITCODE -ne 0) { throw 'Could not read restored import files.' }
            $expectedImports = @{}
            foreach ($entry in $imports) {
                if ($null -eq $entry) { continue }
                $expectedImports["$($entry.company_id)/$($entry.id)"] = "$([string]$entry.checksum_sha256)|$([string]$entry.byte_size)"
            }
            foreach ($row in @($importRows)) {
                if ([string]::IsNullOrWhiteSpace($row)) { continue }
                $parts = $row.Split('|')
                $key = "$($parts[1].Trim())/$($parts[0].Trim())"
                $recorded = "$($parts[2].Trim().ToLowerInvariant())|$($parts[3].Trim())"
                if (-not $expectedImports.ContainsKey($key)) {
                    throw "Restored import file has no backup bytes: $($parts[0].Trim())"
                }
                if ($expectedImports[$key] -ne $recorded) {
                    throw "Restored import file does not match the manifest: $($parts[0].Trim())"
                }
                $expectedImports.Remove($key)
            }
            if ($expectedImports.Count -gt 0) {
                throw 'The backup has import files that are not in the restored database.'
            }
        } elseif ($importCount -gt 0) {
            throw 'The backup has import files but the restored database has no import_files table.'
        }
    }
}

Write-Output "restored_database=$TargetDatabase"
Write-Output "restored_attachment_dir=$destination"
Write-Output "attachment_files_restored=$fileCount"
Write-Output "import_files_restored=$importCount"
