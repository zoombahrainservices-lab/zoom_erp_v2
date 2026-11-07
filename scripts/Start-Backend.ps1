$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Import-ToolPath.ps1')
Update-ZoomToolPath

$Root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'Import-BackendEnv.ps1')
Import-ZoomBackendEnv -EnvFile (Join-Path $Root '.env')

foreach ($name in @(
    'DATABASE_MIGRATOR_USER',
    'DATABASE_MIGRATOR_PASSWORD',
    'POSTGRES_MIGRATOR_USER',
    'POSTGRES_MIGRATOR_PASSWORD'
)) {
    Remove-Item -Path "Env:$name" -ErrorAction SilentlyContinue
}

# A second backend cannot bind the same port. Name whatever holds it, and whether a running
# backend is older than the files here, instead of letting cargo end with a bare socket error.
$bind = if ($env:BACKEND_BIND) { $env:BACKEND_BIND } else { '127.0.0.1:8080' }
$port = [int]$bind.Substring($bind.LastIndexOf(':') + 1)
$listener = Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue | Select-Object -First 1
if ($listener) {
    $owner = Get-Process -Id $listener.OwningProcess -ErrorAction SilentlyContinue
    if ($null -eq $owner -or $owner.ProcessName -ne 'zoom-accounting-backend') {
        $name = if ($owner) { "$($owner.ProcessName) (process $($owner.Id))" } else { "process $($listener.OwningProcess)" }
        Write-Output "Port $port is already used by $name, which is not the Zoom Accounting backend. This script does not stop it. Close that program, or set BACKEND_BIND in .env to another loopback port."
        exit 1
    }

    # Run the same executable with no settings, so a build too old to know --version stops at
    # its configuration check instead of starting a second server.
    $running = 'a build too old to report its version'
    if ($owner.Path -and (Test-Path -LiteralPath $owner.Path)) {
        $info = New-Object System.Diagnostics.ProcessStartInfo $owner.Path, '--version'
        $info.UseShellExecute = $false
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $info.CreateNoWindow = $true
        foreach ($key in @($info.EnvironmentVariables.Keys)) {
            if ($key -match '^(BACKEND_|DATABASE_|POSTGRES_|SESSION_|ATTACHMENT_|CORS_|DEMO_)') {
                $info.EnvironmentVariables.Remove($key)
            }
        }
        $probe = [System.Diagnostics.Process]::Start($info)
        $line = $probe.StandardOutput.ReadLine()
        if (-not $probe.WaitForExit(5000)) {
            $probe.Kill()
        }
        if ($line -like 'zoom-accounting-backend *') {
            $running = $line
        }
    }

    $sources = @(Get-ChildItem -LiteralPath (Join-Path $Root 'backend\src'), (Join-Path $Root 'backend\migrations') -Recurse -File) +
        @(foreach ($file in 'Cargo.toml', 'Cargo.lock', 'build.rs') { Get-Item -LiteralPath (Join-Path $Root "backend\$file") })
    $newest = $sources | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    $started = $owner.StartTime
    Write-Output "The backend is already running on $bind as process $($owner.Id), started $($started.ToString('yyyy-MM-dd HH:mm:ss'))."
    Write-Output "Running: $running"
    if ($newest.LastWriteTime -gt $started) {
        Write-Output "Backend files changed after it started ($($newest.Name), $($newest.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))), so it is running older code."
        Write-Output "Stop it with Ctrl+C in its terminal (or Stop-Process -Id $($owner.Id)), then run this script again. This script does not stop it."
        exit 1
    }
    Write-Output 'No backend file changed after it started. Nothing else was started.'
    exit 0
}

$cargoExe = Join-Path $env:USERPROFILE '.cargo\bin\cargo.exe'
Set-Location (Join-Path $Root 'backend')
& $cargoExe run --bin zoom-accounting-backend
exit $LASTEXITCODE
