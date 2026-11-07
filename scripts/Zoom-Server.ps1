# One startup path for the accounting server on this computer:
# PostgreSQL in Docker, the Rust API, and the local web gateway.
# It does not change Windows power settings.
# It does not publish PostgreSQL. Port 5432 stays on 127.0.0.1.
# The external connector starts only with -External, and only after MFA
# verification and a real hostname. It does not open a quick tunnel.
param(
    [Parameter(Position = 0)]
    [ValidateSet('start', 'stop', 'restart', 'status')]
    [string]$Action = 'status',
    [switch]$External
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$State = Join-Path $env:LOCALAPPDATA 'ZoomAccounting\server'
$LogDir = Join-Path $State 'logs'
$BackendPid = Join-Path $State 'backend.pid'
$GatewayPid = Join-Path $State 'gateway.pid'
$ConnectorPid = Join-Path $State 'connector.pid'
$MfaMarker = Join-Path $State 'mfa-verified.txt'

function Get-Listener([int]$Port) {
    @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue) |
        Select-Object -First 1
}

function Assert-LoopbackPort([int]$Port, [string]$Name) {
    $rows = @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue)
    foreach ($row in $rows) {
        if ($row.LocalAddress -ne '127.0.0.1' -and $row.LocalAddress -ne '::1') {
            throw "$Name is listening on $($row.LocalAddress):$Port. It must stay on this computer. Nothing was opened."
        }
    }
}

function Stop-PidFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) {
        return
    }
    $raw = (Get-Content -LiteralPath $Path -ErrorAction SilentlyContinue | Select-Object -First 1)
    Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    $id = 0
    if (-not [int]::TryParse([string]$raw, [ref]$id)) {
        return
    }
    $process = Get-Process -Id $id -ErrorAction SilentlyContinue
    if ($process) {
        Stop-Process -Id $id -Force -ErrorAction SilentlyContinue
        $process.WaitForExit(8000) | Out-Null
    }
}

function Test-HttpOk([string]$Url) {
    try {
        $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 3
        return $response.StatusCode -eq 200
    } catch {
        return $false
    }
}

function Wait-HttpOk([string]$Url, [int]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do {
        if (Test-HttpOk $Url) {
            return $true
        }
        Start-Sleep -Milliseconds 400
    } while ((Get-Date) -lt $deadline)
    return $false
}

function Get-BackendExe {
    Join-Path $Root 'backend\target\debug\zoom-accounting-backend.exe'
}

function Start-Database {
    if (Get-Listener 55432) {
        throw 'Port 55432 is in use. That is the separate packaged launcher, not this server. Close it before starting the company server.'
    }
    $previous = Get-Location
    try {
        Set-Location $Root
        & docker compose up -d
        if ($LASTEXITCODE -ne 0) {
            throw 'Docker did not start PostgreSQL.'
        }
    } finally {
        Set-Location $previous
    }
    $deadline = (Get-Date).AddSeconds(90)
    do {
        $health = & docker inspect --format '{{.State.Health.Status}}' zoom-accounting-postgres 2>$null
        if ($health -eq 'healthy') {
            Assert-LoopbackPort 5432 'PostgreSQL'
            return
        }
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $deadline)
    throw 'PostgreSQL did not become healthy. The database volume was not deleted.'
}

function Start-Api {
    Assert-LoopbackPort 8080 'The accounting API'
    if (Get-Listener 8080) {
        Write-Output 'The accounting API is already listening on 127.0.0.1:8080.'
        return
    }
    $exe = Get-BackendExe
    if (-not (Test-Path -LiteralPath $exe)) {
        throw "Missing $exe. From backend, run: cargo build --bin zoom-accounting-backend"
    }
    . (Join-Path $PSScriptRoot 'Import-BackendEnv.ps1')
    Import-ZoomBackendEnv -EnvFile (Join-Path $Root '.env')
    New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
    $process = Start-Process -FilePath $exe `
        -WorkingDirectory (Join-Path $Root 'backend') `
        -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $LogDir 'backend.out.log') `
        -RedirectStandardError (Join-Path $LogDir 'backend.err.log') `
        -PassThru
    Set-Content -LiteralPath $BackendPid -Value $process.Id -Encoding ascii
    if (-not (Wait-HttpOk 'http://127.0.0.1:8080/health' 40)) {
        throw 'The accounting API did not become ready. See the log in %LOCALAPPDATA%\ZoomAccounting\server\logs.'
    }
    if (-not (Test-HttpOk 'http://127.0.0.1:8080/db-health')) {
        throw 'The accounting API is up but the database check failed.'
    }
    Assert-LoopbackPort 8080 'The accounting API'
    Write-Output "Accounting API listening on http://127.0.0.1:8080 (process $($process.Id))."
}

function Start-Gateway {
    Assert-LoopbackPort 8090 'The web gateway'
    if (Get-Listener 8090) {
        Write-Output 'The web gateway is already listening on 127.0.0.1:8090.'
        return
    }
    $web = Join-Path $Root 'desktop\build\web\index.html'
    if (-not (Test-Path -LiteralPath $web)) {
        throw 'Missing desktop\build\web. Run .\scripts\Build-Web.ps1 first.'
    }
    $dart = Join-Path $env:USERPROFILE 'Develop\flutter\bin\cache\dart-sdk\bin\dart.exe'
    if (-not (Test-Path -LiteralPath $dart)) {
        throw 'dart.exe was not found in the Flutter SDK.'
    }
    New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
    $process = Start-Process -FilePath $dart -ArgumentList @(
        'run',
        (Join-Path $Root 'scripts\preview_proxy.dart'),
        (Join-Path $Root 'desktop\build\web'),
        'http://127.0.0.1:8080'
    ) -WorkingDirectory $Root -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput (Join-Path $LogDir 'gateway.out.log') `
        -RedirectStandardError (Join-Path $LogDir 'gateway.err.log')
    Set-Content -LiteralPath $GatewayPid -Value $process.Id -Encoding ascii
    if (-not (Wait-HttpOk 'http://127.0.0.1:8090/health' 20)) {
        throw 'The web gateway did not become ready.'
    }
    Assert-LoopbackPort 8090 'The web gateway'
    Write-Output "Web gateway listening on http://127.0.0.1:8090 (process $($process.Id))."
}

function Start-Connector {
    if (-not $External) {
        Write-Output 'External connector: not requested.'
        return
    }
    $config = Join-Path $Root 'deploy\cloudflared\config.yml'
    if (-not (Test-Path -LiteralPath $config)) {
        throw 'Missing deploy\cloudflared\config.yml.'
    }
    $text = Get-Content -LiteralPath $config -Raw
    if ($text -match 'REPLACE_WITH_' -or $text -match 'trycloudflare') {
        throw 'The external connector has no stable hostname. A quick tunnel is not started.'
    }
    if ($text -notmatch 'http://127\.0\.0\.1:8090') {
        throw 'The external connector must publish only the local web gateway on 127.0.0.1:8090.'
    }
    if ($text -match '5432' -or $text -match '127\.0\.0\.1:8080') {
        throw 'The external connector must not publish PostgreSQL or the API port.'
    }
    if (-not (Test-Path -LiteralPath $MfaMarker)) {
        throw 'MFA has not been verified. The external connector was not started.'
    }
    $cloudflared = Join-Path $env:LOCALAPPDATA 'cloudflared\cloudflared.exe'
    if (-not (Test-Path -LiteralPath $cloudflared)) {
        throw 'cloudflared is not installed in %LOCALAPPDATA%\cloudflared.'
    }
    $process = Start-Process -FilePath $cloudflared -ArgumentList @(
        'tunnel', '--config', $config, '--no-autoupdate', 'run'
    ) -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput (Join-Path $LogDir 'connector.out.log') `
        -RedirectStandardError (Join-Path $LogDir 'connector.err.log')
    Set-Content -LiteralPath $ConnectorPid -Value $process.Id -Encoding ascii
    Write-Output "External connector started (process $($process.Id)). PostgreSQL was not published."
}

function Stop-Server {
    Stop-PidFile $ConnectorPid
    Stop-PidFile $GatewayPid
    $gateway = Get-Listener 8090
    if ($gateway) {
        $owner = Get-Process -Id $gateway.OwningProcess -ErrorAction SilentlyContinue
        if ($owner -and $owner.ProcessName -eq 'dart') {
            Stop-Process -Id $owner.Id -Force -ErrorAction SilentlyContinue
        }
    }
    Stop-PidFile $BackendPid
    $api = Get-Listener 8080
    if ($api) {
        $owner = Get-Process -Id $api.OwningProcess -ErrorAction SilentlyContinue
        if ($owner -and $owner.ProcessName -eq 'zoom-accounting-backend') {
            Stop-Process -Id $owner.Id -Force -ErrorAction SilentlyContinue
        }
    }
    $previous = Get-Location
    try {
        Set-Location $Root
        & docker compose stop
    } finally {
        Set-Location $previous
    }
    Write-Output 'Stopped the gateway, API, and PostgreSQL container. The database volume was kept.'
}

function Show-Status {
    Write-Output 'Windows power settings were not changed.'
    $previous = Get-Location
    try {
        Set-Location $Root
        & docker inspect --format '{{.State.Health.Status}}' zoom-accounting-postgres
    } catch {
        Write-Output 'PostgreSQL container: not running'
    } finally {
        Set-Location $previous
    }
    foreach ($port in 5432, 8080, 8090) {
        $rows = @(Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue)
        if ($rows.Count -eq 0) {
            Write-Output "Port ${port}: not listening"
        } else {
            foreach ($row in $rows) {
                Write-Output "Port ${port}: $($row.LocalAddress) process $($row.OwningProcess)"
            }
        }
    }
    if (Test-HttpOk 'http://127.0.0.1:8080/health') {
        Write-Output 'API health: ok'
    } else {
        Write-Output 'API health: not ready'
    }
    if (Test-HttpOk 'http://127.0.0.1:8080/db-health') {
        Write-Output 'Database health: ok'
    } else {
        Write-Output 'Database health: not ready'
    }
    if (Test-HttpOk 'http://127.0.0.1:8090/health') {
        Write-Output 'Web gateway: ok'
    } else {
        Write-Output 'Web gateway: not ready'
    }
    $cloudflared = Get-Process -Name 'cloudflared' -ErrorAction SilentlyContinue
    if ($cloudflared) {
        Write-Output "External connector process: $($cloudflared.Id -join ', ')"
    } else {
        Write-Output 'External connector: not running'
    }
    if (Test-Path -LiteralPath $MfaMarker) {
        Write-Output 'MFA verification marker: present'
    } else {
        Write-Output 'MFA verification marker: not present'
    }
    $config = Join-Path $Root 'deploy\cloudflared\config.yml'
    if (Test-Path -LiteralPath $config) {
        $text = Get-Content -LiteralPath $config -Raw
        if ($text -match 'REPLACE_WITH_') {
            Write-Output 'Stable hostname: not configured'
        } else {
            Write-Output 'Stable hostname: configured'
        }
    }
}

New-Item -ItemType Directory -Force -Path $State | Out-Null
switch ($Action) {
    'start' {
        Start-Database
        Start-Api
        Start-Gateway
        Start-Connector
        Show-Status
    }
    'stop' { Stop-Server }
    'restart' {
        Stop-Server
        Start-Database
        Start-Api
        Start-Gateway
        Start-Connector
        Show-Status
    }
    'status' { Show-Status }
}
