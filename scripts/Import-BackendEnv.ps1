function Import-ZoomBackendEnv {
    param(
        [Parameter(Mandatory = $true)]
        [string]$EnvFile
    )

    if (-not (Test-Path -LiteralPath $EnvFile)) {
        throw "Missing $EnvFile. From the project root, run .\scripts\Initialize-LocalConfig.ps1"
    }

    $allowed = @(
        'BACKEND_BIND',
        'DATABASE_HOST',
        'DATABASE_PORT',
        'DATABASE_NAME',
        'DATABASE_USER',
        'DATABASE_PASSWORD',
        'DATABASE_CONNECT_TIMEOUT_SECS',
        'DATABASE_QUERY_TIMEOUT_SECS',
        'SESSION_MAC_KEY',
        'ATTACHMENT_DIR',
        'ATTACHMENT_MAX_BYTES',
        'ATTACHMENT_UPLOAD_CONCURRENCY',
        'CORS_ALLOWED_ORIGINS',
        'DEMO_ENVIRONMENT',
        'MFA_REQUIRED',
        'ZOOM_INVOICE_LIST_PILOT'
    )

    foreach ($name in @(
        'POSTGRES_ADMIN_USER',
        'POSTGRES_ADMIN_PASSWORD',
        'POSTGRES_APP_USER',
        'POSTGRES_APP_PASSWORD',
        'POSTGRES_PASSWORD',
        'POSTGRES_MIGRATOR_USER',
        'POSTGRES_MIGRATOR_PASSWORD',
        'DATABASE_MIGRATOR_USER',
        'DATABASE_MIGRATOR_PASSWORD'
    )) {
        Remove-Item -Path "Env:$name" -ErrorAction SilentlyContinue
    }

    Get-Content -LiteralPath $EnvFile | ForEach-Object {
        $line = $_.Trim()
        if ($line.Length -eq 0 -or $line.StartsWith('#')) {
            return
        }

        $separator = $line.IndexOf('=')
        if ($separator -lt 1) {
            return
        }

        $key = $line.Substring(0, $separator).Trim()
        $value = $line.Substring($separator + 1).Trim()
        if ($value.Length -ge 2 -and $value.StartsWith('"') -and $value.EndsWith('"')) {
            $value = $value.Substring(1, $value.Length - 2)
        }

        if ($allowed -contains $key) {
            Set-Item -Path "Env:$key" -Value $value
        }
    }
}

function Import-ZoomMigratorEnv {
    param(
        [Parameter(Mandatory = $true)]
        [string]$EnvFile
    )

    if (-not (Test-Path -LiteralPath $EnvFile)) {
        throw "Missing $EnvFile. From the project root, run .\scripts\Initialize-LocalConfig.ps1"
    }

    $wanted = @(
        'DATABASE_HOST',
        'DATABASE_PORT',
        'DATABASE_NAME',
        'DATABASE_USER',
        'DATABASE_PASSWORD',
        'DATABASE_MIGRATOR_USER',
        'DATABASE_MIGRATOR_PASSWORD',
        'DATABASE_CONNECT_TIMEOUT_SECS',
        'DATABASE_QUERY_TIMEOUT_SECS',
        'SESSION_MAC_KEY'
    )

    foreach ($name in @(
        'POSTGRES_ADMIN_USER',
        'POSTGRES_ADMIN_PASSWORD',
        'POSTGRES_APP_USER',
        'POSTGRES_APP_PASSWORD',
        'POSTGRES_PASSWORD',
        'POSTGRES_MIGRATOR_USER',
        'POSTGRES_MIGRATOR_PASSWORD'
    )) {
        Remove-Item -Path "Env:$name" -ErrorAction SilentlyContinue
    }

    $found = @{}
    Get-Content -LiteralPath $EnvFile | ForEach-Object {
        $line = $_.Trim()
        if ($line.Length -eq 0 -or $line.StartsWith('#')) {
            return
        }
        $separator = $line.IndexOf('=')
        if ($separator -lt 1) {
            return
        }
        $key = $line.Substring(0, $separator).Trim()
        $value = $line.Substring($separator + 1).Trim()
        if ($wanted -contains $key) {
            Set-Item -Path "Env:$key" -Value $value
            $found[$key] = $true
        }
    }

    foreach ($key in @('DATABASE_MIGRATOR_USER', 'DATABASE_MIGRATOR_PASSWORD')) {
        if (-not $found.ContainsKey($key)) {
            throw "Missing $key in $EnvFile. Run .\scripts\Apply-Migrations.ps1 once to add the migration role."
        }
    }
}
