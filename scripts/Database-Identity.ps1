# Read the PostgreSQL server the container is actually connected to.
# A remediation write must see port 5433 and cluster_name zoom-erp-remediation.

function Get-ZoomDatabaseIdentity {
    param(
        [Parameter(Mandatory = $true)][string]$Container,
        [Parameter(Mandatory = $true)][string]$User,
        [Parameter(Mandatory = $true)][string]$Password
    )
    # TCP, not the container socket. A socket has no inet_server_port, and the
    # disposable server is published only on 127.0.0.1:5433.
    $sql = "SELECT inet_server_port()::text || '|' || current_setting('cluster_name', true)"
    $raw = docker exec -e "PGPASSWORD=$Password" $Container psql --host 127.0.0.1 --port 5433 --username $User --dbname postgres --no-password --tuples-only --no-align --command $sql
    if ($LASTEXITCODE -ne 0) {
        throw 'Could not read the database server identity.'
    }
    $line = @($raw | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Last 1)
    if ($line.Count -lt 1) {
        throw 'The database server identity was empty.'
    }
    $parts = $line[0].ToString().Trim().Split('|')
    if ($parts.Count -lt 2) {
        throw 'The database server identity could not be read.'
    }
    [pscustomobject]@{
        Port    = $parts[0].Trim()
        Cluster = $parts[1].Trim()
    }
}

function Assert-ZoomRemediationServer {
    param(
        [Parameter(Mandatory = $true)][string]$Container,
        [Parameter(Mandatory = $true)][string]$User,
        [Parameter(Mandatory = $true)][string]$Password
    )
    $identity = Get-ZoomDatabaseIdentity -Container $Container -User $User -Password $Password
    if ($identity.Port -ne '5433' -or $identity.Cluster -ne 'zoom-erp-remediation') {
        throw "Refusing database write. Connected to port $($identity.Port), cluster $($identity.Cluster)."
    }
    $identity
}

function Assert-NotLiveAttachmentRoot {
    param([Parameter(Mandatory = $true)][string]$Path)
    $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    $local = [Environment]::GetFolderPath('LocalApplicationData')
    if ([string]::IsNullOrWhiteSpace($local)) {
        return
    }
    $live = [System.IO.Path]::GetFullPath((Join-Path $local 'ZoomAccounting\attachments')).TrimEnd('\')
    if ($full.Equals($live, [System.StringComparison]::OrdinalIgnoreCase) -or
        $full.StartsWith($live + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        throw 'Refusing to use the live attachment directory.'
    }
}
